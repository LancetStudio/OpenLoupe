import AppKit
import OpenLoupeCore
import SwiftUI
import simd

struct InspectorSidebarView: View {
    @Bindable var controller: SlideDocumentController

    var body: some View {
        VStack(spacing: 0) {
            CapsuleSegmentedControl(
                options: [
                    (.channels, "Channels"),
                    (.info, "Slide Info")
                ],
                selection: $controller.inspectorTab
            )
            .padding(.horizontal, OpenLoupeDesign.pageContentInset)
            .padding(.top, 14)
            .padding(.bottom, 10)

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
        }
        .frame(width: 316)
        .background(.background)
    }

    // MARK: - Channels Tab

    @ViewBuilder
    private var channelsTab: some View {
        if let meta = controller.metadata {
            if meta.colorMode == .fluorescenceMultiChannel {
                // Quick Actions Card
                VStack(spacing: 10) {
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
                .workspaceSectionCard(padding: 14)

                // Individual Fluorescence Channel Cards
                ForEach($controller.channelSettings) { $setting in
                    let channelMeta = meta.channels.first(where: { $0.id == setting.id })
                    ChannelControlCard(
                        setting: $setting,
                        channelMeta: channelMeta,
                        onToggle: { controller.toggleChannelVisibility(id: setting.id) },
                        onSolo: { controller.soloChannel(id: setting.id) },
                        onChange: { controller.notifyChannelParametersChanged() }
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
                        ? String(format: NSLocalizedString("Fluorescence (%lld ch)", comment: ""), Int64(meta.channels.count))
                        : String(localized: "Brightfield RGB"))
                    infoRow("Dimensions", "\(meta.baseWidth.formatted()) × \(meta.baseHeight.formatted()) px")
                    if let pw = meta.physicalWidthMillimeters, let ph = meta.physicalHeightMillimeters {
                        infoRow("Physical Size", String(format: "%.2f × %.2f mm", pw, ph))
                    }
                    if let obj = meta.objectiveMagnification {
                        infoRow("Objective", "\(Int(obj))×")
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

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Menu {
                    ForEach(Self.presetColors, id: \.0) { label, rgb in
                        Button(LocalizedStringKey(label)) {
                            setting.color = rgb
                            onChange()
                        }
                    }
                } label: {
                    Circle()
                        .fill(swiftUIColor)
                        .frame(width: 16, height: 16)
                        .overlay(Circle().stroke(Color.primary.opacity(0.18), lineWidth: 0.75))
                }
                .menuStyle(.borderlessButton)
                .frame(width: 22)
                .help("Change pseudocolor")

                VStack(alignment: .leading, spacing: 1) {
                    Text(setting.name)
                        .font(OpenLoupeDesign.rowTitleFont.weight(.medium))
                        .lineLimit(1)
                    if let em = channelMeta?.emissionWavelengthNm {
                        Text(String(
                            format: NSLocalizedString("Em %lld nm · %lld-bit", comment: ""),
                            Int64(em.rounded()),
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
        .workspaceSectionCard(padding: 14)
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
