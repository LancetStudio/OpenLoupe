import AppKit
import OpenLoupeCore
import SwiftUI
import simd

struct InspectorSidebarView: View {
    @Bindable var controller: SlideDocumentController

    var body: some View {
        VStack(spacing: 0) {
            // Unified top card: tab switcher + fluorescence quick actions share
            // the exact same horizontal bounds as every card below (ShutterMap style).
            VStack(spacing: 10) {
                CapsuleSegmentedControl(
                    options: [
                        (.channels, "Channels"),
                        (.info, "Slide Info")
                    ],
                    selection: $controller.inspectorTab
                )

                if controller.inspectorTab == .channels,
                   controller.metadata?.colorMode == .fluorescenceMultiChannel {
                    Button {
                        controller.applyAutoContrast()
                    } label: {
                        Label(
                            controller.isComputingAutoContrast ? "Analyzing…" : "Auto",
                            systemImage: "wand.and.stars"
                        )
                    }
                    .buttonStyle(ProminentCapsuleButtonStyle(height: 36))
                    .disabled(controller.isComputingAutoContrast)

                    HStack(spacing: 8) {
                        Button("All On") {
                            controller.showAllChannels()
                        }
                        .buttonStyle(SoftCapsuleButtonStyle(height: 32))

                        Button("Reset") {
                            controller.resetAllChannels()
                        }
                        .buttonStyle(SoftCapsuleButtonStyle(height: 32))
                    }
                }
            }
            .workspaceSectionCard()
            .padding(.horizontal, OpenLoupeDesign.pageContentInset)
            .padding(.top, OpenLoupeDesign.pageContentInset)
            .padding(.bottom, OpenLoupeDesign.sectionSpacing)

            ScrollView {
                VStack(alignment: .leading, spacing: OpenLoupeDesign.sectionSpacing) {
                    switch controller.inspectorTab {
                    case .channels:
                        channelsTab
                    case .info:
                        infoTab
                    }
                }
                .padding(.horizontal, OpenLoupeDesign.pageContentInset)
                .padding(.bottom, OpenLoupeDesign.pageContentInset)
            }
            .scrollIndicators(.hidden)
        }
        .frame(width: 316)
        .background(.background)
    }

    // MARK: - Channels Tab

    @ViewBuilder
    private var channelsTab: some View {
        if let meta = controller.metadata {
            if meta.colorMode == .fluorescenceMultiChannel {
                // Individual Fluorescence Channel Cards
                ForEach($controller.channelSettings) { $setting in
                    let channelMeta = meta.channels.first(where: { $0.id == setting.id })
                    ChannelControlCard(
                        setting: $setting,
                        channelMeta: channelMeta,
                        onToggle: { controller.toggleChannelVisibility(id: setting.id) },
                        onSolo: { controller.soloChannel(id: setting.id) },
                        onChange: { controller.notifyChannelParametersChanged() },
                        onRename: { newName in controller.renameChannel(id: setting.id, newName: newName) }
                    )
                }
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
    }
}

private struct ChannelControlCard: View {
    @Binding var setting: ChannelDisplaySetting
    let channelMeta: SlideChannel?
    let onToggle: () -> Void
    let onSolo: () -> Void
    let onChange: () -> Void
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
                    setting.color = SIMD3<Float>(
                        Float(rgb.redComponent),
                        Float(rgb.greenComponent),
                        Float(rgb.blueComponent)
                    )
                    onChange()
                }
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Button {
                    showColorPopover.toggle()
                } label: {
                    Circle()
                        .fill(swiftUIColor)
                        .frame(width: 18, height: 18)
                        .overlay(
                            Circle()
                                .strokeBorder(Color.primary.opacity(0.22), lineWidth: 1)
                        )
                        .shadow(color: swiftUIColor.opacity(0.35), radius: 2, y: 0.5)
                        .frame(width: 22, height: 22)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("Change pseudocolor")
                .popover(isPresented: $showColorPopover, arrowEdge: .leading) {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Self.presetColors, id: \.0) { label, rgb in
                            Button {
                                setting.color = rgb
                                onChange()
                                showColorPopover = false
                            } label: {
                                HStack(spacing: 8) {
                                    Circle()
                                        .fill(Color(red: Double(rgb.x), green: Double(rgb.y), blue: Double(rgb.z)))
                                        .frame(width: 13, height: 13)
                                        .overlay(Circle().strokeBorder(Color.primary.opacity(0.2), lineWidth: 0.75))
                                    Text(LocalizedStringKey(label))
                                        .font(.subheadline)
                                    Spacer(minLength: 10)
                                    if isColorClose(setting.color, rgb) {
                                        Image(systemName: "checkmark")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(OpenLoupeDesign.primaryTint)
                                    }
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }

                        Divider()
                            .padding(.vertical, 4)

                        ColorPicker("Custom Color", selection: customColorBinding, supportsOpacity: false)
                            .font(.subheadline)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                    }
                    .padding(8)
                    .frame(width: 196)
                }

                VStack(alignment: .leading, spacing: 2) {
                    if isEditingName {
                        HStack(spacing: 4) {
                            TextField(originalName, text: $nameDraft)
                                .textFieldStyle(.plain)
                                .font(OpenLoupeDesign.rowTitleFont.weight(.medium))
                                .focused($isNameFieldFocused)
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
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                        .frame(width: 18, height: 18)
                                        .contentShape(Circle())
                                }
                                .buttonStyle(.plain)
                                .help("Restore default channel name")
                            }

                            Button {
                                commitRename()
                            } label: {
                                Image(systemName: "return")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(OpenLoupeDesign.primaryTint)
                                    .frame(width: 18, height: 18)
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .help("Rename Channel")
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(Color.primary.opacity(0.07))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(OpenLoupeDesign.primaryTint.opacity(0.75), lineWidth: 1)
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
                                    .foregroundStyle(.tertiary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Click to rename channel")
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
                    }
                }

                Spacer(minLength: 4)

                Button(action: onSolo) {
                    Text("S")
                        .font(.caption.weight(.semibold))
                        .frame(width: 24, height: 22)
                        .background(Capsule().fill(Color.primary.opacity(0.07)))
                }
                .buttonStyle(.plain)
                .help("Solo this channel (click again to restore)")

                Toggle("", isOn: Binding(
                    get: { setting.isVisible },
                    set: { _ in onToggle() }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .tint(OpenLoupeDesign.enabledSwitchTint)
                .help("Toggle channel visibility")
            }

            if setting.isVisible {
                VStack(spacing: 6) {
                    sliderRow(
                        label: "Min",
                        value: Binding(
                            get: { Double(setting.minLevel) },
                            set: { v in
                                setting.minLevel = Float(min(v, Double(setting.maxLevel) - 0.002))
                                onChange()
                            }
                        ),
                        range: 0...0.995,
                        format: formatPercent(setting.minLevel)
                    )

                    sliderRow(
                        label: "Max",
                        value: Binding(
                            get: { Double(setting.maxLevel) },
                            set: { v in
                                setting.maxLevel = Float(max(v, Double(setting.minLevel) + 0.002))
                                onChange()
                            }
                        ),
                        range: 0.002...1.0,
                        format: formatPercent(setting.maxLevel)
                    )

                    sliderRow(
                        label: "γ",
                        value: Binding(
                            get: { Double(setting.gamma) },
                            set: { v in
                                setting.gamma = Float(v)
                                onChange()
                            }
                        ),
                        range: 0.3...2.5,
                        format: String(format: "%.2f", setting.gamma)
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

    private func sliderRow(label: LocalizedStringKey, value: Binding<Double>, range: ClosedRange<Double>, format: String) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 28, alignment: .leading)
            Slider(value: value, in: range)
                .controlSize(.small)
                .tint(OpenLoupeDesign.primaryTint)
            Text(format)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 42, alignment: .trailing)
        }
    }
}
