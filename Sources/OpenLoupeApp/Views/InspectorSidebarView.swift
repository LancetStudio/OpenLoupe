import OpenLoupeCore
import SwiftUI
import simd

struct InspectorSidebarView: View {
    @Bindable var controller: SlideDocumentController
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorScheme) private var colorScheme
    private var languageStore: AppLanguageStore { .shared }

    private var primarySectionTitle: String {
        controller.metadata?.colorMode == .brightfieldRGB
            ? languageStore.string("Adjust")
            : languageStore.string("Channels")
    }

    var body: some View {
        VStack(spacing: 0) {
            // Keep only the compact section switcher pinned so narrow / AX3-AX5 heights always leave
            // generous room for scrolling channels and controls together.
            InspectorSectionSegmentedControl(
                selection: $controller.inspectorTab,
                channelsTitle: primarySectionTitle,
                infoTitle: languageStore.string("Slide Info"),
                accessibilityLabel: languageStore.string("Inspector Section")
            )
            .frame(maxWidth: .infinity)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, OpenLoupeDesign.pageContentInset)
            .padding(.top, 12)
            .padding(.bottom, 12)

            Divider()
                .opacity(0.6)

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        switch controller.inspectorTab {
                        case .channels:
                            channelsTab
                        case .info:
                            infoTab
                        }
                    }
                    .padding(.horizontal, OpenLoupeDesign.pageContentInset)
                    .padding(.top, 12)
                    .padding(.bottom, OpenLoupeDesign.pageContentInset)
                }
                .onChange(of: controller.soloedChannelID) { _, id in
                    if let id, controller.inspectorTab == .channels {
                        proxy.scrollTo(id, anchor: .top)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(OpenLoupeDesign.background, ignoresSafeAreaEdges: .all)
    }

    // MARK: - Channels Tab

    @ViewBuilder
    private var channelActionsToolbar: some View {
        VStack(spacing: 10) {
            #if os(iOS)
            if typeSize.isAccessibilitySize {
                VStack(spacing: 8) {
                    autoContrastButton
                    channelResetButtons
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        autoContrastButton.fixedSize(horizontal: true, vertical: false)
                        channelResetButtons
                    }
                    VStack(spacing: 8) {
                        autoContrastButton
                        channelResetButtons
                    }
                }
            }
            #else
            VStack(spacing: 8) {
                autoContrastButton
                channelResetButtons
            }
            #endif

            if let id = controller.soloedChannelID,
               let channel = controller.channelSettings.first(where: { $0.id == id }) {
                let originalName = controller.metadata?.channels.first(where: { $0.id == id })?.name ?? channel.name
                let soloDisplayName = (channel.name == originalName)
                    ? localizedChannelDisplayName(channel.name, using: languageStore)
                    : channel.name
                HStack(spacing: 6) {
                    Button("Previous Channel", systemImage: "chevron.left") {
                        controller.stepSoloChannel(forward: false)
                    }
                    .labelStyle(.iconOnly)
                    .accessibilityIdentifier("channels.previous")
                    Button {
                        controller.soloChannel(id: id)
                    } label: {
                        HStack(spacing: 5) {
                            Text(soloDisplayName).lineLimit(1)
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(OpenLoupeDesign.secondaryText(for: colorScheme))
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .accessibilityLabel(languageStore.format("Exit Solo: %@", soloDisplayName))
                    .accessibilityIdentifier("channels.restore")
                    Button("Next Channel", systemImage: "chevron.right") {
                        controller.stepSoloChannel(forward: true)
                    }
                    .labelStyle(.iconOnly)
                    .accessibilityIdentifier("channels.next")
                }
                .buttonStyle(.bordered)
                .foregroundStyle(.primary)
                .buttonBorderShape(typeSize.isAccessibilitySize ? .roundedRectangle(radius: 14) : .capsule)
                .disabled(controller.isLoading)
            }
        }
    }

    private var autoContrastButton: some View {
        Button {
            controller.applyAutoContrast()
        } label: {
            Label(
                controller.isComputingAutoContrast ? "Analyzing…" : "Auto",
                systemImage: "wand.and.stars"
            )
            .frame(maxWidth: .infinity)
        }
        .prominentCapsuleActionButton(controlSize: .regular)
        .disabled(controller.isLoading || controller.isComputingAutoContrast)
    }

    private var channelResetButtons: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 8))
            : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            Button {
                controller.showAllChannels()
            } label: {
                Text("All On")
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity)
            }
            .softCapsuleActionButton(controlSize: .regular)
            .disabled(controller.isLoading)

            Button {
                controller.resetAllChannels()
            } label: {
                Text("Reset")
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity)
            }
            .softCapsuleActionButton(controlSize: .regular)
            .disabled(controller.isLoading)
        }
    }

    @ViewBuilder
    private var channelsTab: some View {
        if let meta = controller.metadata {
            if meta.colorMode == .fluorescenceMultiChannel {
                let channelMetaByID = Dictionary(
                    meta.channels.map { ($0.id, $0) },
                    uniquingKeysWith: { first, _ in first }
                )
                VStack(alignment: .leading, spacing: 12) {
                    channelActionsToolbar

                    ForEach(controller.channelSettings) { setting in
                        let channelMeta = channelMetaByID[setting.id]
                        ChannelControlCard(
                            setting: setting,
                            channelMeta: channelMeta,
                            isSoloed: controller.isChannelSoloed(id: setting.id),
                            onToggle: { controller.toggleChannelVisibility(id: setting.id) },
                            onSolo: { controller.soloChannel(id: setting.id) },
                            onSetColor: { rgb in controller.setChannelColor(id: setting.id, color: rgb) },
                            onSetColorLive: { rgb in controller.setChannelColorLive(id: setting.id, color: rgb) },
                            onFlushColorEdit: { controller.flushPendingChannelEdits() },
                            onBeginLevelsDrag: { controller.beginChannelLevelDrag(id: setting.id) },
                            onUpdateLevels: { minVal, maxVal in
                                controller.updateChannelLevelsLive(
                                    id: setting.id,
                                    minLevel: minVal,
                                    maxLevel: maxVal
                                )
                            },
                            onEndLevelsDrag: { controller.endChannelLevelDrag(id: setting.id) },
                            onBeginGammaDrag: { controller.beginChannelGammaDrag(id: setting.id) },
                            onUpdateGamma: { gamma in
                                controller.updateChannelGammaLive(id: setting.id, gamma: gamma)
                            },
                            onEndGammaDrag: { controller.endChannelGammaDrag(id: setting.id) },
                            onRename: { newName in controller.renameChannel(id: setting.id, newName: newName) }
                        )
                        .id(setting.id)
                    }
                }
                .id(controller.slideGeneration)
                .disabled(controller.isLoading)
            } else {
                BrightfieldAdjustmentsSection(
                    controller: controller,
                    hasEmbeddedICCProfile: meta.hasEmbeddedICCProfile
                )
                .id(controller.slideGeneration)
                .disabled(controller.isLoading)
            }
        }
    }

    // MARK: - Slide Info Tab

    @ViewBuilder
    private var infoTab: some View {
        if let meta = controller.metadata {
            VStack(alignment: .leading, spacing: 10) {
                Text("Overview")
                    .font(OpenLoupeDesign.sectionTitleFont)
                    .accessibilityAddTraits(.isHeader)
                VStack(spacing: 8) {
                    infoRow("Format", meta.format.localizedName)
                    infoRow("Mode", meta.colorMode == .fluorescenceMultiChannel
                        ? AppLanguageStore.shared.format("Fluorescence (%lld ch)", Int64(meta.channels.count))
                        : AppLanguageStore.shared.string("Brightfield RGB"))
                    infoRow("Dimensions", "\(meta.baseWidth.formatted()) × \(meta.baseHeight.formatted()) px")
                    if let pw = meta.physicalWidthMillimeters, let ph = meta.physicalHeightMillimeters {
                        infoRow("Physical Size", String(format: "%.2f × %.2f mm", pw, ph))
                    }
                    if let obj = meta.objectiveMagnification, obj.isFinite, obj > 0, obj <= 10_000 {
                        let magText = abs(obj - obj.rounded()) < 0.05
                            ? "\(Int(obj.rounded()))×"
                            : String(format: "%.2g×", obj)
                        infoRow("Objective", magText)
                    }
                    if let mppX = meta.micronsPerPixelX {
                        if let mppY = meta.micronsPerPixelY, abs(mppY - mppX) / max(mppX, 1e-6) > 0.005 {
                            infoRow("Resolution", String(format: "X %.4f · Y %.4f µm/px", mppX, mppY))
                        } else {
                            infoRow("Resolution", String(format: "%.4f µm/px", mppX))
                        }
                    }
                    infoRow("Pyramid Levels", "\(meta.levels.count)")
                    if meta.hasEmbeddedICCProfile {
                        infoRow(
                            "Color Profile",
                            languageStore.string(
                                controller.brightfieldSettings.applyEmbeddedICCProfile
                                    ? "Embedded ICC"
                                    : "Embedded ICC (Off)"
                            )
                        )
                    }
                }
            }
            .workspaceSectionCard()

            if !meta.properties.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Scanner Properties")
                        .font(OpenLoupeDesign.sectionTitleFont)
                        .accessibilityAddTraits(.isHeader)
                    VStack(spacing: 7) {
                        ForEach(meta.properties.keys.sorted(), id: \.self) { key in
                            if let val = meta.properties[key] {
                                infoRow(LocalizedStringKey(key), localizedPropertyValue(val, forKey: key))
                            }
                        }
                    }
                }
                .workspaceSectionCard()
            }

            if !controller.associatedImages.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Associated Images")
                        .font(OpenLoupeDesign.sectionTitleFont)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(AssociatedImageKind.allCases) { kind in
                        if let img = controller.associatedImages[kind] {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(LocalizedStringKey(kind.rawValue.capitalized))
                                    .font(OpenLoupeDesign.rowDetailFont.weight(.medium))
                                    .foregroundStyle(OpenLoupeDesign.secondaryText(for: colorScheme))
                                Image(decorative: img, scale: 1)
                                    .resizable()
                                    .aspectRatio(contentMode: .fit)
                                    .frame(maxHeight: 112)
                                    .frame(maxWidth: .infinity)
                                    .background(Color.primary.opacity(0.05))
                                    .clipShape(RoundedRectangle(cornerRadius: OpenLoupeDesign.rowHighlightCornerRadius, style: .continuous))
                                    .accessibilityLabel(LocalizedStringKey(kind.rawValue.capitalized))
                            }
                        }
                    }
                }
                .workspaceSectionCard()
            }

            Text("For research and educational use only. Not for clinical diagnosis.")
                .font(.caption)
                .foregroundStyle(OpenLoupeDesign.secondaryText(for: colorScheme))
                .padding(.horizontal, 4)
        }
    }

    private func localizedPropertyValue(_ rawValue: String, forKey key: String) -> String {
        switch key {
        case "TIFF Layout":
            switch rawValue {
            case "BigTIFF (64-bit)", "Classic TIFF (32-bit)":
                return languageStore.string(rawValue)
            default:
                return rawValue
            }
        case "Compression":
            if rawValue == "Uncompressed" {
                return languageStore.string("Uncompressed")
            }
            if rawValue.hasPrefix("Code "), let code = Int64(rawValue.dropFirst(5)) {
                return languageStore.format("Code %lld", code)
            }
            return rawValue
        case "Bit Depth":
            if rawValue.hasSuffix("-bit"), let bits = Int64(rawValue.dropLast(4)) {
                return languageStore.format("%lld-bit", bits)
            }
            return rawValue
        default:
            return rawValue
        }
    }

    private func infoRow(_ label: LocalizedStringKey, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(OpenLoupeDesign.rowDetailFont)
                .foregroundStyle(OpenLoupeDesign.secondaryText(for: colorScheme))
            Spacer(minLength: 8)
            Text(value)
                .font(OpenLoupeDesign.rowDetailFont.monospacedDigit())
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
        .accessibilityElement(children: .combine)
    }
}

#if os(iOS)
private struct InspectorSectionSegmentedControl: View {
    @Binding var selection: SlideDocumentController.InspectorTab
    let channelsTitle: String
    let infoTitle: String
    let accessibilityLabel: String

    var body: some View {
        Picker(accessibilityLabel, selection: $selection) {
            Text(channelsTitle).tag(SlideDocumentController.InspectorTab.channels)
            Text(infoTitle).tag(SlideDocumentController.InspectorTab.info)
        }
        .pickerStyle(.segmented)
        .buttonBorderShape(.capsule)
    }
}
#else
private struct InspectorSectionSegmentedControl: NSViewRepresentable {
    @Binding var selection: SlideDocumentController.InspectorTab
    let channelsTitle: String
    let infoTitle: String
    let accessibilityLabel: String

    func makeCoordinator() -> Coordinator {
        Coordinator(selection: $selection)
    }

    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl(
            labels: [channelsTitle, infoTitle],
            trackingMode: .selectOne,
            target: context.coordinator,
            action: #selector(Coordinator.selectionChanged(_:))
        )
        control.segmentStyle = .capsule
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            // The segment style alone leaves the track and selection rectangular.
            control.borderShape = .capsule
        }
        #endif
        control.segmentDistribution = .fillEqually
        control.controlSize = .regular
        control.setContentHuggingPriority(.defaultLow, for: .horizontal)
        control.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        control.setAccessibilityLabel(accessibilityLabel)
        control.selectedSegment = selection == .channels ? 0 : 1
        return control
    }

    func updateNSView(_ nsView: NSSegmentedControl, context: Context) {
        context.coordinator.selection = $selection
        if nsView.label(forSegment: 0) != channelsTitle {
            nsView.setLabel(channelsTitle, forSegment: 0)
        }
        if nsView.label(forSegment: 1) != infoTitle {
            nsView.setLabel(infoTitle, forSegment: 1)
        }
        if nsView.accessibilityLabel() != accessibilityLabel {
            nsView.setAccessibilityLabel(accessibilityLabel)
        }
        let targetIndex = selection == .channels ? 0 : 1
        if nsView.selectedSegment != targetIndex {
            nsView.selectedSegment = targetIndex
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        var selection: Binding<SlideDocumentController.InspectorTab>

        init(selection: Binding<SlideDocumentController.InspectorTab>) {
            self.selection = selection
        }

        @objc func selectionChanged(_ sender: NSSegmentedControl) {
            let next: SlideDocumentController.InspectorTab = sender.selectedSegment == 0 ? .channels : .info
            if selection.wrappedValue != next {
                selection.wrappedValue = next
            }
        }
    }
}

#endif

private struct ChannelControlCard: View {
    let setting: ChannelDisplaySetting
    let channelMeta: SlideChannel?
    let isSoloed: Bool
    let onToggle: () -> Void
    let onSolo: () -> Void
    let onSetColor: (SIMD3<Float>) -> Void
    let onSetColorLive: (SIMD3<Float>) -> Void
    let onFlushColorEdit: () -> Void
    let onBeginLevelsDrag: () -> Void
    let onUpdateLevels: (Float?, Float?) -> Void
    let onEndLevelsDrag: () -> Void
    let onBeginGammaDrag: () -> Void
    let onUpdateGamma: (Float) -> Void
    let onEndGammaDrag: () -> Void
    let onRename: (String) -> Void

    #if os(iOS)
    @Environment(\.self) private var environment
    #endif
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorScheme) private var colorScheme
    @State private var showColorPopover = false
    @State private var isEditingName = false
    @State private var nameDraft = ""
    @FocusState private var isNameFieldFocused: Bool

    private static let presetColors: [(String, SIMD3<Float>)] = [
        ("DAPI Blue", SIMD3<Float>(0.15, 0.45, 1.00)),
        ("Green (520)", SIMD3<Float>(0.10, 0.95, 0.25)),
        ("Yellow (570)", SIMD3<Float>(1.00, 0.85, 0.10)),
        ("Orange (620)", SIMD3<Float>(1.00, 0.45, 0.10)),
        ("Magenta", SIMD3<Float>(1.00, 0.15, 0.90)),
        ("Red (690)", SIMD3<Float>(1.00, 0.15, 0.18)),
        ("Cyan", SIMD3<Float>(0.05, 0.92, 0.98)),
        ("White", SIMD3<Float>(0.96, 0.96, 0.96))
    ]

    private var originalName: String {
        channelMeta?.name ?? setting.name
    }

    private var localizedOriginalName: String {
        localizedChannelDisplayName(originalName)
    }

    private var isCustomNamed: Bool {
        setting.name != originalName
    }

    private var currentPresetColorName: String {
        if let match = Self.presetColors.first(where: { isColorClose(setting.color, $0.1) }) {
            return AppLanguageStore.shared.string(match.0)
        }
        return AppLanguageStore.shared.string("Custom Color")
    }

    private func beginRename() {
        nameDraft = displayChannelName
        isEditingName = true
        #if os(macOS)
        DispatchQueue.main.async {
            isNameFieldFocused = true
        }
        #endif
    }

    private func cancelRename() {
        isEditingName = false
        isNameFieldFocused = false
    }

    private func commitRename() {
        guard isEditingName else { return }
        let trimmed = nameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        isEditingName = false
        isNameFieldFocused = false
        if trimmed.isEmpty || trimmed == localizedOriginalName {
            onRename("")
        } else {
            onRename(trimmed)
        }
    }

    private func restoreOriginalName() {
        isEditingName = false
        isNameFieldFocused = false
        onRename("")
    }

    private func isColorClose(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Bool {
        abs(a.x - b.x) < 0.04 && abs(a.y - b.y) < 0.04 && abs(a.z - b.z) < 0.04
    }

    private var customColorBinding: Binding<Color> {
        Binding(
            get: { swiftUIColor },
            set: { newColor in
                #if os(iOS)
                let rgb = newColor.resolve(in: environment)
                onSetColorLive(SIMD3(rgb.red, rgb.green, rgb.blue))
                #else
                let ns = NSColor(newColor)
                if let rgb = ns.usingColorSpace(.deviceRGB) ?? ns.usingColorSpace(.sRGB) {
                    onSetColorLive(SIMD3<Float>(
                        Float(rgb.redComponent),
                        Float(rgb.greenComponent),
                        Float(rgb.blueComponent)
                    ))
                }
                #endif
            }
        )
    }

    private var colorSwatchButton: some View {
        Button {
            showColorPopover.toggle()
        } label: {
            Circle()
                .fill(swiftUIColor)
                .frame(width: 18, height: 18)
                .overlay(
                    Circle()
                        .strokeBorder(Color.primary.opacity(0.24), lineWidth: 1)
                )
                .shadow(color: swiftUIColor.opacity(0.35), radius: 2, y: 0.5)
        }
        .buttonStyle(InteractiveIconButtonStyle(minWidth: 26, minHeight: 26))
        .accessibilityLabel(AppLanguageStore.shared.format("Change Pseudocolor for %@", displayChannelName))
        .accessibilityValue(currentPresetColorName)
        .help("Change Pseudocolor")
        .popover(isPresented: $showColorPopover, arrowEdge: .leading) {
            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Self.presetColors, id: \.0) { label, rgb in
                        let selected = isColorClose(setting.color, rgb)
                        Button {
                            onSetColor(rgb)
                            showColorPopover = false
                        } label: {
                            HStack(spacing: 8) {
                                Circle()
                                    .fill(Color(red: Double(rgb.x), green: Double(rgb.y), blue: Double(rgb.z)))
                                    .frame(width: 13, height: 13)
                                    .overlay(Circle().strokeBorder(Color.primary.opacity(0.22), lineWidth: 0.75))
                                    .accessibilityHidden(true)
                                Text(LocalizedStringKey(label))
                                    .font(.subheadline)
                                Spacer(minLength: 10)
                                if selected {
                                    Image(systemName: "checkmark")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(OpenLoupeDesign.primaryTint)
                                        .accessibilityHidden(true)
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                        }
                        .buttonStyle(InteractiveRowButtonStyle(cornerRadius: 7, showsRestingFill: false))
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }

                    Divider()
                        .padding(.vertical, 4)

                    ColorPicker("Custom Color", selection: customColorBinding, supportsOpacity: false)
                        .font(.subheadline)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                }
                .padding(8)
            }
            .frame(minWidth: 204, idealWidth: 224, maxHeight: 360)
            .environment(\.locale, AppLanguageStore.shared.effectiveLocale)
            #if os(iOS)
            .presentationCompactAdaptation(horizontal: .popover, vertical: .sheet)
            #endif
        }
        .onChange(of: showColorPopover) { _, isPresented in
            if !isPresented {
                onFlushColorEdit()
            }
        }
    }

    @ViewBuilder
    private var channelTitleAndMeta: some View {
        VStack(alignment: .leading, spacing: 2) {
            #if os(macOS)
            if isEditingName {
                HStack(spacing: 4) {
                    TextField("Channel Name", text: $nameDraft, prompt: Text(localizedOriginalName))
                        .textFieldStyle(.plain)
                        .labelsHidden()
                        .font(OpenLoupeDesign.rowTitleFont.weight(.medium))
                        .focused($isNameFieldFocused)
                        .accessibilityLabel(AppLanguageStore.shared.format("Channel Name for %@", localizedOriginalName))
                        .onSubmit {
                            commitRename()
                        }
                        .onExitCommand {
                            cancelRename()
                        }

                    if isCustomNamed || !nameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button {
                            restoreOriginalName()
                        } label: {
                            Image(systemName: "arrow.counterclockwise")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(InteractiveIconButtonStyle(minWidth: 24, minHeight: 24))
                        .accessibilityLabel("Restore Default Channel Name")
                        .help("Restore Default Channel Name")
                    }

                    Button {
                        commitRename()
                    } label: {
                        Image(systemName: "return")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(OpenLoupeDesign.primaryTint)
                    }
                    .buttonStyle(InteractiveIconButtonStyle(minWidth: 24, minHeight: 24))
                    .accessibilityLabel("Rename Channel")
                    .help("Rename Channel")
                }
                .padding(.leading, 7)
                .padding(.trailing, 3)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.primary.opacity(0.07))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(OpenLoupeDesign.primaryTint.opacity(0.80), lineWidth: 1)
                )
                .onAppear {
                    DispatchQueue.main.async {
                        isNameFieldFocused = true
                    }
                }
                .onChange(of: isNameFieldFocused) { _, focused in
                    if !focused && isEditingName {
                        commitRename()
                    }
                }
            } else {
                renameLabelButton
            }
            #else
            renameLabelButton
            #endif

            if let em = channelMeta?.emissionWavelengthNm,
               em.isFinite, em > 0, em <= 100_000,
               let roundedEm = Int64(exactly: em.rounded()) {
                Text(AppLanguageStore.shared.format(
                    "Em %lld nm · %lld-bit",
                    roundedEm,
                    Int64(channelMeta?.bitDepth ?? 8)
                ))
                .font(.caption)
                .foregroundStyle(OpenLoupeDesign.secondaryText(for: colorScheme))
                .padding(.leading, 4)
            }
        }
        .layoutPriority(1)
    }

    private var displayChannelName: String {
        isCustomNamed ? setting.name : localizedOriginalName
    }

    private var renameLabelButton: some View {
        Button {
            beginRename()
        } label: {
            HStack(spacing: 5) {
                Text(displayChannelName)
                    .font(OpenLoupeDesign.rowTitleFont.weight(.medium))
                    .multilineTextAlignment(.leading)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                if isCustomNamed {
                    Text(localizedOriginalName)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(OpenLoupeDesign.secondaryText(for: colorScheme))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.primary.opacity(0.06)))
                        .lineLimit(1)
                }
                Image(systemName: "pencil")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(OpenLoupeDesign.secondaryText(for: colorScheme))
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
        }
        .buttonStyle(InteractiveRowButtonStyle(cornerRadius: 6, showsRestingFill: false))
        .accessibilityLabel(AppLanguageStore.shared.format("Rename Channel %@", displayChannelName))
        .help("Click to Rename Channel")
    }

    private var channelControlsCluster: some View {
        HStack(spacing: 8) {
            Button(action: onSolo) {
                Text("S")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(isSoloed ? OpenLoupeDesign.primaryTint : .primary)
            }
            .buttonStyle(InteractiveIconButtonStyle(minWidth: 28, minHeight: 26, showsRestingFill: true, isActive: isSoloed))
            .accessibilityLabel(AppLanguageStore.shared.format("Show Only Channel %@", displayChannelName))
            .accessibilityAddTraits(isSoloed ? .isSelected : [])
            .help("Show Only This Channel")

            Toggle(
                AppLanguageStore.shared.format("Show Channel %@", displayChannelName),
                isOn: Binding(
                    get: { setting.isVisible },
                    set: { _ in onToggle() }
                )
            )
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
            .tint(OpenLoupeDesign.switchTint)
            .help("Toggle Channel Visibility")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 8) {
                        colorSwatchButton
                        channelTitleAndMeta
                    }
                    HStack {
                        Spacer(minLength: 0)
                        channelControlsCluster
                    }
                }
            } else {
                HStack(spacing: 6) {
                    colorSwatchButton
                    channelTitleAndMeta
                    Spacer(minLength: 4)
                    channelControlsCluster
                }
            }

            if setting.isVisible {
                VStack(spacing: 6) {
                    sliderRow(
                        label: "Min",
                        accessibilityName: AppLanguageStore.shared.format("%@ Minimum Level", displayChannelName),
                        value: Binding(
                            get: { Double(setting.minLevel) },
                            set: { v in
                                let clamped = Float(min(v, Double(setting.maxLevel) - 0.002))
                                onUpdateLevels(clamped, nil)
                            }
                        ),
                        range: 0...0.995,
                        format: formatPercent(setting.minLevel),
                        onEditingChanged: { editing in
                            if editing {
                                onBeginLevelsDrag()
                            } else {
                                onEndLevelsDrag()
                            }
                        }
                    )

                    sliderRow(
                        label: "Max",
                        accessibilityName: AppLanguageStore.shared.format("%@ Maximum Level", displayChannelName),
                        value: Binding(
                            get: { Double(setting.maxLevel) },
                            set: { v in
                                let clamped = Float(max(v, Double(setting.minLevel) + 0.002))
                                onUpdateLevels(nil, clamped)
                            }
                        ),
                        range: 0.002...1.0,
                        format: formatPercent(setting.maxLevel),
                        onEditingChanged: { editing in
                            if editing {
                                onBeginLevelsDrag()
                            } else {
                                onEndLevelsDrag()
                            }
                        }
                    )

                    sliderRow(
                        label: "γ",
                        accessibilityName: AppLanguageStore.shared.format("%@ Gamma", displayChannelName),
                        value: Binding(
                            get: { Double(setting.gamma) },
                            set: { v in
                                onUpdateGamma(Float(v))
                            }
                        ),
                        range: 0.3...2.5,
                        format: String(format: "%.2f", setting.gamma),
                        onEditingChanged: { editing in
                            if editing {
                                onBeginGammaDrag()
                            } else {
                                onEndGammaDrag()
                            }
                        }
                    )
                }
            }
        }
        .workspaceSectionCard()
        #if os(iOS)
        .alert(
            AppLanguageStore.shared.format("Rename Channel %@", localizedOriginalName),
            isPresented: $isEditingName
        ) {
            TextField("Channel Name", text: $nameDraft, prompt: Text(localizedOriginalName))
            if isCustomNamed {
                Button("Restore Default Channel Name") {
                    restoreOriginalName()
                }
            }
            Button("Rename Channel") {
                commitRename()
            }
            Button("Cancel", role: .cancel) {
                cancelRename()
            }
        }
        #endif
    }

    private func formatPercent(_ value: Float) -> String {
        let pct = Double(value) * 100.0
        if value > 0.0005 && value < 0.10 {
            return String(format: "%.1f%%", pct)
        }
        return "\(Int(pct.rounded()))%"
    }

    private var swiftUIColor: Color {
        Color(red: Double(setting.color.x), green: Double(setting.color.y), blue: Double(setting.color.z))
    }

    @ViewBuilder
    private func sliderRow(
        label: LocalizedStringKey,
        accessibilityName: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        format: String,
        onEditingChanged: @escaping (Bool) -> Void
    ) -> some View {
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(label)
                        .font(.caption)
                        .foregroundStyle(OpenLoupeDesign.secondaryText(for: colorScheme))
                        .lineLimit(1)
                        .accessibilityHidden(true)
                    Spacer(minLength: 8)
                    Text(format)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .accessibilityHidden(true)
                }
                Slider(value: value, in: range, onEditingChanged: onEditingChanged)
                    .labelsHidden()
                    .controlSize(.small)
                    .tint(OpenLoupeDesign.primaryTint)
                    .accessibilityLabel(accessibilityName)
                    .accessibilityValue(format)
            }
        } else {
            HStack(spacing: 8) {
                Text(label)
                    .font(.caption)
                    .foregroundStyle(OpenLoupeDesign.secondaryText(for: colorScheme))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(minWidth: 34, alignment: .leading)
                    .accessibilityHidden(true)
                Slider(value: value, in: range, onEditingChanged: onEditingChanged)
                    .labelsHidden()
                    .controlSize(.small)
                    .tint(OpenLoupeDesign.primaryTint)
                    .accessibilityLabel(accessibilityName)
                    .accessibilityValue(format)
                Text(format)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(minWidth: 44, alignment: .trailing)
                    .accessibilityHidden(true)
            }
        }
    }
}

@MainActor
private func localizedChannelDisplayName(
    _ rawName: String,
    using languageStore: AppLanguageStore = .shared
) -> String {
    if rawName.hasPrefix("Channel "),
       let num = Int64(rawName.dropFirst(8)), num > 0 {
        return languageStore.format("Channel %lld", num)
    }
    return rawName
}

private struct BrightfieldAdjustmentsSection: View {
    @Bindable var controller: SlideDocumentController
    let hasEmbeddedICCProfile: Bool
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorScheme) private var colorScheme
    private var languageStore: AppLanguageStore { .shared }

    private var settings: BrightfieldDisplaySetting {
        controller.brightfieldSettings
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button {
                controller.resetBrightfieldSettings()
            } label: {
                Label("Reset", systemImage: "arrow.counterclockwise")
                    .frame(maxWidth: .infinity)
            }
            .softCapsuleActionButton(controlSize: .regular)
            .disabled(controller.isLoading || settings.isDefault)
            .accessibilityIdentifier("brightfield.reset")

            VStack(alignment: .leading, spacing: 12) {
                Label("Brightfield Display", systemImage: "sun.max")
                    .font(OpenLoupeDesign.sectionTitleFont)
                    .accessibilityAddTraits(.isHeader)

                VStack(spacing: 10) {
                    adjustmentSliderRow(
                        parameter: .brightness,
                        label: "Brightness",
                        accessibilityName: languageStore.string("Brightness"),
                        accessibilityID: "brightfield.brightness",
                        value: Binding(
                            get: { Double(settings.brightness) },
                            set: { controller.updateBrightfieldDisplayLive(parameter: .brightness, value: Float($0)) }
                        ),
                        range: Double(BrightfieldDisplaySetting.brightnessRange.lowerBound)...Double(BrightfieldDisplaySetting.brightnessRange.upperBound),
                        formattedValue: formatSignedPercent(settings.brightness)
                    )

                    adjustmentSliderRow(
                        parameter: .contrast,
                        label: "Contrast",
                        accessibilityName: languageStore.string("Contrast"),
                        accessibilityID: "brightfield.contrast",
                        value: Binding(
                            get: { Double(settings.contrast) },
                            set: { controller.updateBrightfieldDisplayLive(parameter: .contrast, value: Float($0)) }
                        ),
                        range: Double(BrightfieldDisplaySetting.contrastRange.lowerBound)...Double(BrightfieldDisplaySetting.contrastRange.upperBound),
                        formattedValue: formatPercent(settings.contrast)
                    )

                    adjustmentSliderRow(
                        parameter: .gamma,
                        label: "Gamma",
                        accessibilityName: languageStore.string("Gamma"),
                        accessibilityID: "brightfield.gamma",
                        value: Binding(
                            get: { Double(settings.gamma) },
                            set: { controller.updateBrightfieldDisplayLive(parameter: .gamma, value: Float($0)) }
                        ),
                        range: Double(BrightfieldDisplaySetting.gammaRange.lowerBound)...Double(BrightfieldDisplaySetting.gammaRange.upperBound),
                        formattedValue: String(format: "%.2f", settings.gamma)
                    )

                    adjustmentSliderRow(
                        parameter: .saturation,
                        label: "Saturation",
                        accessibilityName: languageStore.string("Saturation"),
                        accessibilityID: "brightfield.saturation",
                        value: Binding(
                            get: { Double(settings.saturation) },
                            set: { controller.updateBrightfieldDisplayLive(parameter: .saturation, value: Float($0)) }
                        ),
                        range: Double(BrightfieldDisplaySetting.saturationRange.lowerBound)...Double(BrightfieldDisplaySetting.saturationRange.upperBound),
                        formattedValue: formatPercent(settings.saturation)
                    )
                }
            }
            .workspaceSectionCard()

            if hasEmbeddedICCProfile {
                VStack(alignment: .leading, spacing: 8) {
                    if typeSize.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: 8) {
                            Label("Embedded ICC Profile", systemImage: "paintpalette")
                                .font(OpenLoupeDesign.sectionTitleFont)
                            HStack {
                                Spacer(minLength: 0)
                                iccToggle
                            }
                        }
                    } else {
                        HStack(spacing: 8) {
                            Label("Embedded ICC Profile", systemImage: "paintpalette")
                                .font(OpenLoupeDesign.sectionTitleFont)
                            Spacer(minLength: 8)
                            iccToggle
                        }
                    }

                    Text("Apply the slide’s embedded ICC color profile. Turn off to view raw scanner colors.")
                        .font(OpenLoupeDesign.rowDetailFont)
                        .foregroundStyle(OpenLoupeDesign.secondaryText(for: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .workspaceSectionCard()
            }
        }
    }

    private var iccToggle: some View {
        Toggle(
            "Apply Embedded ICC Profile",
            isOn: Binding(
                get: { settings.applyEmbeddedICCProfile },
                set: { controller.setBrightfieldEmbeddedICCEnabled($0) }
            )
        )
        .labelsHidden()
        .toggleStyle(.switch)
        .controlSize(.small)
        .tint(OpenLoupeDesign.switchTint)
        .accessibilityIdentifier("brightfield.iccToggle")
    }

    private func adjustmentSliderRow(
        parameter: SlideDocumentController.BrightfieldAdjustmentParameter,
        label: LocalizedStringKey,
        accessibilityName: String,
        accessibilityID: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        formattedValue: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 2) {
                    Text(label)
                        .font(OpenLoupeDesign.rowDetailFont)
                        .foregroundStyle(OpenLoupeDesign.secondaryText(for: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityHidden(true)
                    Text(formattedValue)
                        .font(.caption.monospacedDigit().weight(.medium))
                        .foregroundStyle(.primary)
                        .accessibilityHidden(true)
                }
            } else {
                HStack {
                    Text(label)
                        .font(OpenLoupeDesign.rowDetailFont)
                        .foregroundStyle(OpenLoupeDesign.secondaryText(for: colorScheme))
                        .lineLimit(1)
                        .accessibilityHidden(true)
                    Spacer(minLength: 8)
                    Text(formattedValue)
                        .font(.caption.monospacedDigit().weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .accessibilityHidden(true)
                }
            }
            Slider(value: value, in: range) { editing in
                if editing {
                    controller.beginBrightfieldDisplayDrag(parameter: parameter)
                } else {
                    controller.endBrightfieldDisplayDrag(parameter: parameter)
                }
            }
            .labelsHidden()
            .controlSize(.small)
            .tint(OpenLoupeDesign.primaryTint)
            .accessibilityLabel(accessibilityName)
            .accessibilityValue(formattedValue)
            .accessibilityIdentifier(accessibilityID)
        }
    }

    private func formatPercent(_ value: Float) -> String {
        "\(Int((Double(value) * 100.0).rounded()))%"
    }

    private func formatSignedPercent(_ value: Float) -> String {
        let pct = Int((Double(value) * 100.0).rounded())
        if pct > 0 { return "+\(pct)%" }
        return "\(pct)%"
    }
}
