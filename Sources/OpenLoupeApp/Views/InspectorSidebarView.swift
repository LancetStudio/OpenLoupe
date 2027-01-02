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
                VStack(alignment: .leading, spacing: 8) {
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
                            onResetLevels: { controller.resetChannelLevels(id: setting.id) },
                            onBeginGammaDrag: { controller.beginChannelGammaDrag(id: setting.id) },
                            onUpdateGamma: { gamma in
                                controller.updateChannelGammaLive(id: setting.id, gamma: gamma)
                            },
                            onEndGammaDrag: { controller.endChannelGammaDrag(id: setting.id) },
                            onResetGamma: { controller.resetChannelGamma(id: setting.id) },
                            onResetChannel: { controller.resetChannel(id: setting.id) },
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

            if meta.colorMode == .fluorescenceMultiChannel && !meta.channels.isEmpty {
                let settingsByID = Dictionary(
                    controller.channelSettings.map { ($0.id, $0) },
                    uniquingKeysWith: { first, _ in first }
                )
                VStack(alignment: .leading, spacing: 10) {
                    Text("Channel Details")
                        .font(OpenLoupeDesign.sectionTitleFont)
                        .accessibilityAddTraits(.isHeader)
                    VStack(spacing: 7) {
                        ForEach(meta.channels) { ch in
                            let liveSetting = settingsByID[ch.id]
                            let liveColor = liveSetting?.color ?? ch.defaultColor
                            let rawName = liveSetting?.name ?? ch.name
                            let displayName = (rawName == ch.name)
                                ? localizedChannelDisplayName(ch.name, using: languageStore)
                                : rawName
                            let specText = channelSpecSummary(for: ch, using: languageStore)
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Circle()
                                    .fill(Color(red: Double(liveColor.x), green: Double(liveColor.y), blue: Double(liveColor.z)))
                                    .frame(width: 9, height: 9)
                                    .overlay(Circle().strokeBorder(Color.primary.opacity(0.22), lineWidth: 0.75))
                                    .accessibilityHidden(true)
                                Text(displayName)
                                    .font(OpenLoupeDesign.rowDetailFont)
                                    .foregroundStyle(OpenLoupeDesign.secondaryText(for: colorScheme))
                                    .lineLimit(1)
                                Spacer(minLength: 8)
                                Text(specText)
                                    .font(OpenLoupeDesign.rowDetailFont.monospacedDigit())
                                    .multilineTextAlignment(.trailing)
                                    .textSelection(.enabled)
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                }
                .workspaceSectionCard()
            }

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
    let onResetLevels: () -> Void
    let onBeginGammaDrag: () -> Void
    let onUpdateGamma: (Float) -> Void
    let onEndGammaDrag: () -> Void
    let onResetGamma: () -> Void
    let onResetChannel: () -> Void
    let onRename: (String) -> Void

    #if os(iOS)
    @Environment(\.self) private var environment
    #endif
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorScheme) private var colorScheme
    @State private var showColorPopover = false
    @State private var isEditingName = false
    @State private var isHoveringName = false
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
        }
        .layoutPriority(1)
    }

    private var channelSpecTooltipSuffix: String? {
        guard let channelMeta else { return nil }
        return channelSpecSummary(for: channelMeta, using: .shared)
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
                    #if os(macOS)
                    .opacity(isHoveringName ? 0.85 : 0.30)
                    #else
                    .opacity(0.65)
                    #endif
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
        }
        .buttonStyle(InteractiveRowButtonStyle(cornerRadius: 6, showsRestingFill: false))
        #if os(macOS)
        .onHover { hovering in
            isHoveringName = hovering
        }
        #endif
        .accessibilityLabel(AppLanguageStore.shared.format("Rename Channel %@", displayChannelName))
        .help(
            channelSpecTooltipSuffix.map {
                AppLanguageStore.shared.format("Click to Rename Channel · %@", $0)
            } ?? AppLanguageStore.shared.string("Click to Rename Channel")
        )
    }

    private var channelControlsCluster: some View {
        HStack(spacing: 6) {
            Button(action: onSolo) {
                Text("Solo")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(isSoloed ? OpenLoupeDesign.primaryTint : .primary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 8)
            }
            .buttonStyle(InteractiveIconButtonStyle(minWidth: 38, minHeight: 26, showsRestingFill: true, isActive: isSoloed))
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

    private var isLevelsModified: Bool {
        setting.minLevel > 0.0005 || setting.maxLevel < 0.9995
    }

    private var isGammaModified: Bool {
        abs(setting.gamma - 1.0) > 0.005
    }

    private var isChannelModified: Bool {
        if isLevelsModified || isGammaModified { return true }
        if let defaultColor = channelMeta?.defaultColor {
            return !isColorClose(setting.color, defaultColor)
        }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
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
                    levelsRangeRow
                    gammaRow
                }
            }
        }
        .workspaceSectionCard(padding: 11)
        .contextMenu {
            Button(isSoloed ? AppLanguageStore.shared.format("Exit Solo: %@", displayChannelName) : AppLanguageStore.shared.string("Show Only This Channel")) {
                onSolo()
            }
            Button("Rename Channel") {
                beginRename()
            }
            Divider()
            Button("Reset Channel") {
                onResetChannel()
            }
            .disabled(!isChannelModified)
        }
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

    @ViewBuilder
    private var levelsRangeRow: some View {
        let rangeText = formatRange(min: setting.minLevel, max: setting.maxLevel)
        let slider = ChannelLevelsRangeSlider(
            minLevel: setting.minLevel,
            maxLevel: setting.maxLevel,
            accentColor: sliderAccentColor,
            minAccessibilityLabel: AppLanguageStore.shared.format("%@ Minimum Level", displayChannelName),
            maxAccessibilityLabel: AppLanguageStore.shared.format("%@ Maximum Level", displayChannelName),
            minAccessibilityValue: formatPercent(setting.minLevel),
            maxAccessibilityValue: formatPercent(setting.maxLevel),
            onBeginDrag: onBeginLevelsDrag,
            onUpdate: onUpdateLevels,
            onEndDrag: onEndLevelsDrag
        )
        .help("Drag handles to adjust min and max levels, or drag the middle bar to shift range. Double-click label or value to reset.")

        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Levels")
                        .font(.caption)
                        .foregroundStyle(OpenLoupeDesign.secondaryText(for: colorScheme))
                        .lineLimit(1)
                        .onTapGesture(count: 2) { onResetLevels() }
                        .accessibilityHidden(true)
                    Spacer(minLength: 8)
                    Text(rangeText)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(isLevelsModified ? .primary : OpenLoupeDesign.secondaryText(for: colorScheme))
                        .lineLimit(1)
                        .onTapGesture(count: 2) { onResetLevels() }
                        .accessibilityHidden(true)
                }
                slider
            }
        } else {
            HStack(spacing: 8) {
                Text("Levels")
                    .font(.caption)
                    .foregroundStyle(OpenLoupeDesign.secondaryText(for: colorScheme))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(minWidth: 44, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { onResetLevels() }
                    .help("Double-click to reset levels")
                    .accessibilityHidden(true)
                slider
                Text(rangeText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(isLevelsModified ? .primary : OpenLoupeDesign.secondaryText(for: colorScheme))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(minWidth: 54, alignment: .trailing)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { onResetLevels() }
                    .help("Double-click to reset levels")
                    .accessibilityHidden(true)
            }
        }
    }

    @ViewBuilder
    private var gammaRow: some View {
        let gammaText = String(format: "%.2f", setting.gamma)
        let slider = ChannelGammaSlider(
            gamma: setting.gamma,
            accentColor: sliderAccentColor,
            accessibilityLabel: AppLanguageStore.shared.format("%@ Gamma", displayChannelName),
            accessibilityValue: gammaText,
            onBeginDrag: onBeginGammaDrag,
            onUpdate: onUpdateGamma,
            onEndDrag: onEndGammaDrag
        )
        .help("Adjust midtone curve (>1 brightens dim signal, <1 suppresses background). Double-click label or value to reset to 1.00.")

        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Gamma")
                        .font(.caption)
                        .foregroundStyle(OpenLoupeDesign.secondaryText(for: colorScheme))
                        .lineLimit(1)
                        .onTapGesture(count: 2) { onResetGamma() }
                        .accessibilityHidden(true)
                    Spacer(minLength: 8)
                    Text(gammaText)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(isGammaModified ? .primary : OpenLoupeDesign.secondaryText(for: colorScheme))
                        .lineLimit(1)
                        .onTapGesture(count: 2) { onResetGamma() }
                        .accessibilityHidden(true)
                }
                slider
            }
        } else {
            HStack(spacing: 8) {
                Text("Gamma")
                    .font(.caption)
                    .foregroundStyle(OpenLoupeDesign.secondaryText(for: colorScheme))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(minWidth: 44, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { onResetGamma() }
                    .help("Double-click to reset gamma to 1.00")
                    .accessibilityHidden(true)
                slider
                Text(gammaText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(isGammaModified ? .primary : OpenLoupeDesign.secondaryText(for: colorScheme))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(minWidth: 54, alignment: .trailing)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { onResetGamma() }
                    .help("Double-click to reset gamma to 1.00")
                    .accessibilityHidden(true)
            }
        }
    }

    private func formatPercentNumber(_ value: Float) -> String {
        let pct = Double(value) * 100.0
        if value > 0.0005 && value < 0.10 {
            return String(format: "%.1f", pct)
        }
        return "\(Int(pct.rounded()))"
    }

    private func formatPercent(_ value: Float) -> String {
        "\(formatPercentNumber(value))%"
    }

    private func formatRange(min: Float, max: Float) -> String {
        "\(formatPercentNumber(min))–\(formatPercentNumber(max))%"
    }

    private var swiftUIColor: Color {
        Color(red: Double(setting.color.x), green: Double(setting.color.y), blue: Double(setting.color.z))
    }

    /// Contrast-safe channel accent for slider tracks in both Light Mode and Dark Mode
    /// (keeps White, Yellow, Green, and Cyan fluorophores crisp on white cards).
    private var sliderAccentColor: Color {
        let r = Double(min(max(setting.color.x, 0), 1))
        let g = Double(min(max(setting.color.y, 0), 1))
        let b = Double(min(max(setting.color.z, 0), 1))
        let maxC = max(r, max(g, b))
        let minC = min(r, min(g, b))
        let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b

        if colorScheme == .dark {
            if luma < 0.22 {
                let lift = 0.35
                return Color(
                    red: r + (1.0 - r) * lift,
                    green: g + (1.0 - g) * lift,
                    blue: b + (1.0 - b) * lift
                )
            }
            return Color(red: r, green: g, blue: b)
        } else {
            if (maxC - minC) < 0.14 && luma > 0.68 {
                return Color(white: 0.42)
            }
            if luma > 0.62 {
                let factor = 0.62 / luma
                return Color(red: r * factor, green: g * factor, blue: b * factor)
            }
            return Color(red: r, green: g, blue: b)
        }
    }
}

// MARK: - Compact Channel-Colored Dual-Thumb Levels Range Slider

private struct ChannelLevelsRangeSlider: View {
    let minLevel: Float
    let maxLevel: Float
    let accentColor: Color
    let minAccessibilityLabel: String
    let maxAccessibilityLabel: String
    let minAccessibilityValue: String
    let maxAccessibilityValue: String
    let onBeginDrag: () -> Void
    let onUpdate: (Float?, Float?) -> Void
    let onEndDrag: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dragMode: DragMode?

    private enum DragMode {
        case minHandle
        case maxHandle
        case window(initialMin: Float, initialMax: Float, startX: CGFloat)
    }

    private var thumbDiameter: CGFloat {
        #if os(iOS)
        typeSize.isAccessibilitySize ? 22 : 19
        #else
        typeSize.isAccessibilitySize ? 16 : 13
        #endif
    }

    private var controlHeight: CGFloat {
        #if os(iOS)
        typeSize.isAccessibilitySize ? 36 : 30
        #else
        typeSize.isAccessibilitySize ? 28 : 22
        #endif
    }

    private var trackHeight: CGFloat {
        #if os(iOS)
        7
        #else
        6
        #endif
    }

    private var dragMinimumDistance: CGFloat {
        #if os(iOS)
        4
        #else
        0
        #endif
    }

    private var handleHitRadius: CGFloat {
        #if os(iOS)
        20
        #else
        12
        #endif
    }

    private var isMinActive: Bool {
        if case .minHandle = dragMode { return true }
        return false
    }

    private var isMaxActive: Bool {
        if case .maxHandle = dragMode { return true }
        return false
    }

    var body: some View {
        GeometryReader { geo in
            let totalWidth = max(thumbDiameter + 2, geo.size.width)
            let thumbRadius = thumbDiameter * 0.5
            let usableWidth = max(1, totalWidth - thumbDiameter)
            let safeMin = CGFloat(min(max(minLevel, 0), 0.995))
            let safeMax = CGFloat(min(max(maxLevel, Float(safeMin) + 0.002), 1.0))
            let minX = thumbRadius + safeMin * usableWidth
            let maxX = thumbRadius + safeMax * usableWidth
            let midY = geo.size.height * 0.5

            ZStack(alignment: .leading) {
                // Clipped background track + channel-colored gradient window + saturated ceiling
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(colorScheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.10))

                    Rectangle()
                        .fill(
                            LinearGradient(
                                colors: [
                                    Color.black.opacity(colorScheme == .dark ? 0.72 : 0.30),
                                    accentColor
                                ],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .frame(width: max(0, maxX - minX), height: trackHeight)
                        .offset(x: minX)

                    Rectangle()
                        .fill(accentColor.opacity(colorScheme == .dark ? 0.88 : 0.82))
                        .frame(width: max(0, totalWidth - maxX), height: trackHeight)
                        .offset(x: maxX)
                }
                .frame(width: totalWidth, height: trackHeight)
                .clipShape(Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(
                            Color.primary.opacity(contrast == .increased ? 0.38 : 0.14),
                            lineWidth: contrast == .increased ? 1.0 : 0.75
                        )
                )
                .position(x: totalWidth * 0.5, y: midY)

                // Left handle (min / background cutoff)
                rangeThumb(
                    dotColor: Color.black.opacity(0.68),
                    dotSize: 3.5,
                    borderColor: Color.primary.opacity(isMinActive ? 0.48 : 0.24),
                    isActive: isMinActive
                )
                .position(x: minX, y: midY)
                .zIndex(isMinActive ? 3 : 1)

                // Right handle (max / signal ceiling)
                rangeThumb(
                    dotColor: accentColor,
                    dotSize: 4.5,
                    borderColor: accentColor.opacity(isMaxActive ? 0.95 : 0.52),
                    isActive: isMaxActive
                )
                .position(x: maxX, y: midY)
                .zIndex(isMaxActive ? 3 : 2)
            }
            .frame(width: totalWidth, height: geo.size.height)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: dragMinimumDistance, coordinateSpace: .local)
                    .onChanged { value in
                        guard isEnabled else { return }
                        if dragMode == nil {
                            let startX = value.startLocation.x
                            let mode = resolveDragMode(startX: startX, minX: minX, maxX: maxX)
                            dragMode = mode
                            onBeginDrag()
                        }
                        guard let mode = dragMode else { return }
                        let fraction = Double((value.location.x - thumbRadius) / usableWidth)
                        switch mode {
                        case .minHandle:
                            let clamped = Float(min(max(fraction, 0.0), min(0.995, Double(maxLevel) - 0.002)))
                            onUpdate(clamped, nil)
                        case .maxHandle:
                            let clamped = Float(min(max(fraction, max(0.002, Double(minLevel) + 0.002)), 1.0))
                            onUpdate(nil, clamped)
                        case .window(let initialMin, let initialMax, let startX):
                            let span = Double(initialMax - initialMin)
                            let delta = Double((value.location.x - startX) / usableWidth)
                            let nextMin = min(max(Double(initialMin) + delta, 0.0), max(0.0, 1.0 - span))
                            let nextMax = min(1.0, max(nextMin + 0.002, nextMin + span))
                            onUpdate(Float(nextMin), Float(nextMax))
                        }
                    }
                    .onEnded { _ in
                        if dragMode != nil {
                            dragMode = nil
                            onEndDrag()
                        }
                    }
            )
        }
        .frame(height: controlHeight)
        .opacity(isEnabled ? 1.0 : 0.45)
        .onDisappear {
            if dragMode != nil {
                dragMode = nil
                onEndDrag()
            }
        }
        .accessibilityRepresentation {
            HStack {
                Slider(
                    value: Binding(
                        get: { Double(minLevel) },
                        set: { v in
                            let clamped = Float(min(max(v, 0.0), Double(maxLevel) - 0.002))
                            onUpdate(clamped, nil)
                        }
                    ),
                    in: 0...0.995,
                    onEditingChanged: { editing in
                        if editing { onBeginDrag() } else { onEndDrag() }
                    }
                )
                .accessibilityLabel(minAccessibilityLabel)
                .accessibilityValue(minAccessibilityValue)

                Slider(
                    value: Binding(
                        get: { Double(maxLevel) },
                        set: { v in
                            let clamped = Float(max(min(v, 1.0), Double(minLevel) + 0.002))
                            onUpdate(nil, clamped)
                        }
                    ),
                    in: 0.002...1.0,
                    onEditingChanged: { editing in
                        if editing { onBeginDrag() } else { onEndDrag() }
                    }
                )
                .accessibilityLabel(maxAccessibilityLabel)
                .accessibilityValue(maxAccessibilityValue)
            }
        }
    }

    private func resolveDragMode(startX: CGFloat, minX: CGFloat, maxX: CGFloat) -> DragMode {
        // Prevent pinning both handles at the extreme ends from trapping the upper/lower thumb.
        if maxLevel <= 0.03 && startX >= maxX - 2 {
            return .maxHandle
        }
        if minLevel >= 0.97 && startX <= minX + 2 {
            return .minHandle
        }
        let distMin = abs(startX - minX)
        let distMax = abs(startX - maxX)
        if distMin <= handleHitRadius || distMax <= handleHitRadius {
            if abs(distMin - distMax) < 0.5 {
                return startX < minX ? .minHandle : .maxHandle
            }
            return distMin < distMax ? .minHandle : .maxHandle
        }
        if startX > minX + handleHitRadius && startX < maxX - handleHitRadius {
            return .window(initialMin: minLevel, initialMax: maxLevel, startX: startX)
        }
        return startX < minX ? .minHandle : .maxHandle
    }

    private func rangeThumb(
        dotColor: Color,
        dotSize: CGFloat,
        borderColor: Color,
        isActive: Bool
    ) -> some View {
        Circle()
            .fill(Color.white)
            .overlay(
                Circle()
                    .fill(dotColor)
                    .frame(width: dotSize, height: dotSize)
            )
            .overlay(
                Circle()
                    .strokeBorder(borderColor, lineWidth: isActive ? 1.5 : 1.0)
            )
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.45 : 0.24), radius: isActive ? 3 : 2, y: 1)
            .frame(width: thumbDiameter, height: thumbDiameter)
            .scaleEffect((!reduceMotion && isActive) ? 1.12 : 1.0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: isActive)
    }
}

// MARK: - Compact Centered Bipolar Channel Gamma Slider

private struct ChannelGammaSlider: View {
    let gamma: Float
    let accentColor: Color
    let accessibilityLabel: String
    let accessibilityValue: String
    let onBeginDrag: () -> Void
    let onUpdate: (Float) -> Void
    let onEndDrag: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isDragging = false

    private var thumbDiameter: CGFloat {
        #if os(iOS)
        typeSize.isAccessibilitySize ? 22 : 19
        #else
        typeSize.isAccessibilitySize ? 16 : 13
        #endif
    }

    private var controlHeight: CGFloat {
        #if os(iOS)
        typeSize.isAccessibilitySize ? 36 : 30
        #else
        typeSize.isAccessibilitySize ? 28 : 22
        #endif
    }

    private var trackHeight: CGFloat {
        #if os(iOS)
        6
        #else
        5
        #endif
    }

    private var dragMinimumDistance: CGFloat {
        #if os(iOS)
        4
        #else
        0
        #endif
    }

    var body: some View {
        GeometryReader { geo in
            let totalWidth = max(thumbDiameter + 2, geo.size.width)
            let thumbRadius = thumbDiameter * 0.5
            let usableWidth = max(1, totalWidth - thumbDiameter)
            let normPos = CGFloat(ChannelDisplaySetting.normalizedGammaPosition(for: gamma))
            let centerX = thumbRadius + 0.5 * usableWidth
            let thumbX = thumbRadius + normPos * usableWidth
            let fillStart = min(centerX, thumbX)
            let fillWidth = abs(thumbX - centerX)
            let isNeutral = abs(gamma - 1.0) < 0.008
            let midY = geo.size.height * 0.5

            ZStack(alignment: .leading) {
                // Neutral base track + bipolar fill from center (1.00) to current thumb
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(colorScheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.10))

                    if fillWidth > 0.5 {
                        Rectangle()
                            .fill(accentColor.opacity(colorScheme == .dark ? 0.90 : 0.85))
                            .frame(width: fillWidth, height: trackHeight)
                            .offset(x: fillStart)
                    }
                }
                .frame(width: totalWidth, height: trackHeight)
                .clipShape(Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(
                            Color.primary.opacity(contrast == .increased ? 0.36 : 0.12),
                            lineWidth: contrast == .increased ? 1.0 : 0.75
                        )
                )
                .position(x: totalWidth * 0.5, y: midY)

                // Subtle neutral tick at 1.00 center
                Capsule()
                    .fill(Color.primary.opacity(isNeutral ? 0.36 : 0.24))
                    .frame(width: 1.5, height: trackHeight + 4)
                    .position(x: centerX, y: midY)

                // Thumb
                Circle()
                    .fill(Color.white)
                    .overlay(
                        Circle()
                            .fill(isNeutral ? Color.primary.opacity(0.26) : accentColor)
                            .frame(width: isNeutral ? 3.5 : 4.5, height: isNeutral ? 3.5 : 4.5)
                    )
                    .overlay(
                        Circle()
                            .strokeBorder(
                                isNeutral
                                    ? Color.primary.opacity(isDragging ? 0.45 : 0.24)
                                    : accentColor.opacity(isDragging ? 0.95 : 0.55),
                                lineWidth: isDragging ? 1.5 : 1.0
                            )
                    )
                    .shadow(color: .black.opacity(colorScheme == .dark ? 0.45 : 0.24), radius: isDragging ? 3 : 2, y: 1)
                    .frame(width: thumbDiameter, height: thumbDiameter)
                    .scaleEffect((!reduceMotion && isDragging) ? 1.12 : 1.0)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: isDragging)
                    .position(x: thumbX, y: midY)
            }
            .frame(width: totalWidth, height: geo.size.height)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: dragMinimumDistance, coordinateSpace: .local)
                    .onChanged { value in
                        guard isEnabled else { return }
                        if !isDragging {
                            isDragging = true
                            onBeginDrag()
                        }
                        let norm = Double((value.location.x - thumbRadius) / usableWidth)
                        let nextGamma = ChannelDisplaySetting.gammaValue(
                            forNormalizedPosition: norm,
                            snapToNeutralTolerance: 0.02
                        )
                        onUpdate(nextGamma)
                    }
                    .onEnded { _ in
                        if isDragging {
                            isDragging = false
                            onEndDrag()
                        }
                    }
            )
        }
        .frame(height: controlHeight)
        .opacity(isEnabled ? 1.0 : 0.45)
        .onDisappear {
            if isDragging {
                isDragging = false
                onEndDrag()
            }
        }
        .accessibilityRepresentation {
            Slider(
                value: Binding(
                    get: { Double(gamma) },
                    set: { onUpdate(Float($0)) }
                ),
                in: Double(ChannelDisplaySetting.gammaRange.lowerBound)...Double(ChannelDisplaySetting.gammaRange.upperBound),
                onEditingChanged: { editing in
                    if editing { onBeginDrag() } else { onEndDrag() }
                }
            )
            .accessibilityLabel(accessibilityLabel)
            .accessibilityValue(accessibilityValue)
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

@MainActor
private func channelSpecSummary(
    for channel: SlideChannel,
    using languageStore: AppLanguageStore = .shared
) -> String {
    if let em = channel.emissionWavelengthNm,
       em.isFinite, em > 0, em <= 100_000,
       let roundedEm = Int64(exactly: em.rounded()) {
        return languageStore.format(
            "Em %lld nm · %lld-bit",
            roundedEm,
            Int64(channel.bitDepth)
        )
    }
    return languageStore.format("%lld-bit", Int64(channel.bitDepth))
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
