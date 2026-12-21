import AppKit
import OpenLoupeCore
import SwiftUI
import simd

struct InspectorSidebarView: View {
    @Bindable var controller: SlideDocumentController
    private var languageStore: AppLanguageStore { .shared }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 10) {
                InspectorSectionSegmentedControl(
                    selection: $controller.inspectorTab,
                    channelsTitle: languageStore.string("Channels"),
                    infoTitle: languageStore.string("Slide Info"),
                    accessibilityLabel: languageStore.string("Inspector Section")
                )
                .frame(maxWidth: .infinity)
                .fixedSize(horizontal: false, vertical: true)

                if controller.inspectorTab == .channels,
                   controller.metadata?.colorMode == .fluorescenceMultiChannel {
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

                    HStack(spacing: 8) {
                        Button {
                            controller.showAllChannels()
                        } label: {
                            Text("All On")
                                .frame(maxWidth: .infinity)
                        }
                        .softCapsuleActionButton(controlSize: .regular)
                        .disabled(controller.isLoading)

                        Button {
                            controller.resetAllChannels()
                        } label: {
                            Text("Reset")
                                .frame(maxWidth: .infinity)
                        }
                        .softCapsuleActionButton(controlSize: .regular)
                        .disabled(controller.isLoading)
                    }
                }
            }
            .padding(.horizontal, OpenLoupeDesign.pageContentInset)
            .padding(.top, 12)
            .padding(.bottom, 12)

            Divider()
                .opacity(0.6)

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
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor), ignoresSafeAreaEdges: .all)
    }

    // MARK: - Channels Tab

    @ViewBuilder
    private var channelsTab: some View {
        if let meta = controller.metadata {
            if meta.colorMode == .fluorescenceMultiChannel {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(controller.channelSettings) { setting in
                        let channelMeta = meta.channels.first(where: { $0.id == setting.id })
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
                    }
                }
                .id(controller.slideGeneration)
                .disabled(controller.isLoading)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Brightfield RGB Slide", systemImage: "sun.max")
                        .font(OpenLoupeDesign.sectionTitleFont)
                    Text("This slide is stored as brightfield RGB imagery (e.g., H&E or chromogenic IHC). Per-channel fluorescence controls appear automatically for multiplex fluorescence slides.")
                        .font(OpenLoupeDesign.rowDetailFont)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .workspaceSectionCard()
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
                    infoRow("Format", meta.format.rawValue)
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
                    if let mpp = meta.micronsPerPixelX {
                        infoRow("Resolution", String(format: "%.4f µm/px", mpp))
                    }
                    infoRow("Pyramid Levels", "\(meta.levels.count)")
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
                                infoRow(LocalizedStringKey(key), val)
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
                                    .foregroundStyle(.secondary)
                                Image(nsImage: NSImage(cgImage: img, size: NSSize(width: img.width, height: img.height)))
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

            Text("OpenLoupe is intended for research and educational microscopy viewing only — not for clinical diagnosis.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)
        }
    }

    private func infoRow(_ label: LocalizedStringKey, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(OpenLoupeDesign.rowDetailFont)
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(value)
                .font(OpenLoupeDesign.rowDetailFont.monospacedDigit())
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
        .accessibilityElement(children: .combine)
    }
}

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
        control.segmentStyle = .automatic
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
        nameDraft = setting.name
        isEditingName = true
        DispatchQueue.main.async {
            isNameFieldFocused = true
        }
    }

    private func cancelRename() {
        isEditingName = false
        isNameFieldFocused = false
    }

    private func commitRename() {
        guard isEditingName else { return }
        let draft = nameDraft
        isEditingName = false
        isNameFieldFocused = false
        onRename(draft)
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
                let ns = NSColor(newColor)
                if let rgb = ns.usingColorSpace(.deviceRGB) ?? ns.usingColorSpace(.sRGB) {
                    onSetColorLive(SIMD3<Float>(
                        Float(rgb.redComponent),
                        Float(rgb.greenComponent),
                        Float(rgb.blueComponent)
                    ))
                }
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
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
                .accessibilityLabel(AppLanguageStore.shared.format("Change Pseudocolor for %@", setting.name))
                .accessibilityValue(currentPresetColorName)
                .help("Change Pseudocolor")
                .popover(isPresented: $showColorPopover, arrowEdge: .leading) {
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
                    .frame(width: 204)
                }
                .onChange(of: showColorPopover) { _, isPresented in
                    if !isPresented {
                        onFlushColorEdit()
                    }
                }

                VStack(alignment: .leading, spacing: 2) {
                    if isEditingName {
                        HStack(spacing: 4) {
                            TextField("Channel Name", text: $nameDraft, prompt: Text(originalName))
                                .textFieldStyle(.plain)
                                .labelsHidden()
                                .font(OpenLoupeDesign.rowTitleFont.weight(.medium))
                                .focused($isNameFieldFocused)
                                .accessibilityLabel(AppLanguageStore.shared.format("Channel Name for %@", originalName))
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
                                        .font(.system(size: 10.5, weight: .semibold))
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
                                    .font(.system(size: 10.5, weight: .semibold))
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
                        Button {
                            beginRename()
                        } label: {
                            HStack(spacing: 5) {
                                Text(setting.name)
                                    .font(OpenLoupeDesign.rowTitleFont.weight(.medium))
                                    .lineLimit(1)
                                if isCustomNamed {
                                    Text(originalName)
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Capsule().fill(Color.primary.opacity(0.06)))
                                        .lineLimit(1)
                                }
                                Image(systemName: "pencil")
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(.secondary)
                                    .accessibilityHidden(true)
                            }
                            .padding(.horizontal, 4)
                            .padding(.vertical, 2)
                        }
                        .buttonStyle(InteractiveRowButtonStyle(cornerRadius: 6, showsRestingFill: false))
                        .accessibilityLabel(AppLanguageStore.shared.format("Rename Channel %@", setting.name))
                        .help("Click to Rename Channel")
                    }

                    if let em = channelMeta?.emissionWavelengthNm,
                       em.isFinite, em > 0, em <= 100_000,
                       let roundedEm = Int64(exactly: em.rounded()) {
                        Text(AppLanguageStore.shared.format(
                            "Em %lld nm · %lld-bit",
                            roundedEm,
                            Int64(channelMeta?.bitDepth ?? 8)
                        ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 4)
                    }
                }

                Spacer(minLength: 4)

                Button(action: onSolo) {
                    Text("S")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(isSoloed ? OpenLoupeDesign.primaryTint : .primary)
                }
                .buttonStyle(InteractiveIconButtonStyle(minWidth: 28, minHeight: 26, showsRestingFill: true, isActive: isSoloed))
                .accessibilityLabel(AppLanguageStore.shared.format("Solo Channel %@", setting.name))
                .accessibilityAddTraits(isSoloed ? .isSelected : [])
                .help("Solo Channel (Click Again to Restore)")

                Toggle(
                    AppLanguageStore.shared.format("Show Channel %@", setting.name),
                    isOn: Binding(
                        get: { setting.isVisible },
                        set: { _ in onToggle() }
                    )
                )
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .tint(OpenLoupeDesign.enabledSwitchTint)
                .help("Toggle Channel Visibility")
            }

            if setting.isVisible {
                VStack(spacing: 6) {
                    sliderRow(
                        label: "Min",
                        accessibilityName: AppLanguageStore.shared.format("%@ Minimum Level", setting.name),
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
                        accessibilityName: AppLanguageStore.shared.format("%@ Maximum Level", setting.name),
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
                        accessibilityName: AppLanguageStore.shared.format("%@ Gamma", setting.name),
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

    private func sliderRow(
        label: LocalizedStringKey,
        accessibilityName: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        format: String,
        onEditingChanged: @escaping (Bool) -> Void
    ) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 30, alignment: .leading)
                .lineLimit(1)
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
                .frame(width: 40, alignment: .trailing)
                .accessibilityHidden(true)
        }
    }
}
