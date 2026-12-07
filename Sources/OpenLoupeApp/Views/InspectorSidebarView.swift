import AppKit
import OpenLoupeCore
import SwiftUI
import simd

struct InspectorSidebarView: View {
    @Bindable var controller: SlideDocumentController

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $controller.inspectorTab) {
                Text("Channels").tag(SlideDocumentController.InspectorTab.channels)
                Text("Slide Info").tag(SlideDocumentController.InspectorTab.info)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Divider()

            switch controller.inspectorTab {
            case .channels:
                channelsTab
            case .info:
                infoTab
            }
        }
        .frame(width: 296)
        .background(.regularMaterial)
    }

    // MARK: - Channels Tab

    private var channelsTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let meta = controller.metadata {
                    if meta.colorMode == .fluorescenceMultiChannel {
                        HStack(spacing: 8) {
                            Button {
                                controller.applyAutoContrast()
                            } label: {
                                Label(
                                    controller.isComputingAutoContrast ? "Analyzing…" : "Auto",
                                    systemImage: "wand.and.stars"
                                )
                                .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(controller.isComputingAutoContrast)

                            Button {
                                controller.showAllChannels()
                            } label: {
                                Text("All On")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Button {
                                controller.resetAllChannels()
                            } label: {
                                Text("Reset")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }

                        ForEach($controller.channelSettings) { $setting in
                            let channelMeta = meta.channels.first(where: { $0.id == setting.id })
                            ChannelControlCard(
                                setting: $setting,
                                channelMeta: channelMeta,
                                onToggle: { controller.toggleChannelVisibility(id: setting.id) },
                                onSolo: { controller.soloChannel(id: setting.id) },
                                onChange: { controller.requestRender() }
                            )
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 8) {
                            Label("Brightfield RGB Slide", systemImage: "sun.max")
                                .font(.headline)
                            Text("This slide is stored as brightfield RGB imagery (e.g., H&E or chromogenic IHC). Per-channel fluorescence controls appear automatically for multiplex fluorescence slides.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
                    }
                }
            }
            .padding(12)
        }
    }

    // MARK: - Info Tab

    private var infoTab: some View {
        ScrollView {
            if let meta = controller.metadata {
                VStack(alignment: .leading, spacing: 14) {
                    GroupBox("Overview") {
                        VStack(alignment: .leading, spacing: 6) {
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
                        .padding(.vertical, 4)
                    }

                    if !meta.properties.isEmpty {
                        GroupBox("Scanner Properties") {
                            VStack(alignment: .leading, spacing: 5) {
                                ForEach(meta.properties.keys.sorted(), id: \.self) { key in
                                    if let val = meta.properties[key] {
                                        infoRow(LocalizedStringKey(key), val)
                                    }
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }

                    if !controller.associatedImages.isEmpty {
                        GroupBox("Associated Images") {
                            VStack(alignment: .leading, spacing: 10) {
                                ForEach(AssociatedImageKind.allCases) { kind in
                                    if let img = controller.associatedImages[kind] {
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(LocalizedStringKey(kind.rawValue.capitalized))
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(.secondary)
                                            Image(nsImage: NSImage(cgImage: img, size: NSSize(width: img.width, height: img.height)))
                                                .resizable()
                                                .aspectRatio(contentMode: .fit)
                                                .frame(maxHeight: 110)
                                                .frame(maxWidth: .infinity)
                                                .background(Color.black.opacity(0.15))
                                                .clipShape(RoundedRectangle(cornerRadius: 6))
                                        }
                                    }
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }

                    Text("OpenLoupe is intended for research and educational microscopy viewing only — not for clinical diagnosis.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.top, 4)
                }
                .padding(12)
            }
        }
    }

    private func infoRow(_ label: LocalizedStringKey, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(value)
                .font(.caption.monospacedDigit())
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
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button(action: onToggle) {
                    Image(systemName: setting.isVisible ? "eye.fill" : "eye.slash")
                        .foregroundStyle(setting.isVisible ? swiftUIColor : .secondary)
                        .frame(width: 20)
                }
                .buttonStyle(.plain)
                .help("Toggle channel visibility")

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
                        .frame(width: 14, height: 14)
                        .overlay(Circle().stroke(Color.primary.opacity(0.25), lineWidth: 1))
                }
                .menuStyle(.borderlessButton)
                .frame(width: 20)
                .help("Change pseudocolor")

                VStack(alignment: .leading, spacing: 1) {
                    Text(setting.name)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                    if let em = channelMeta?.emissionWavelengthNm {
                        Text("Em \(Int(em)) nm · \(channelMeta?.bitDepth ?? 8)-bit")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                Button("S", action: onSolo)
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help("Solo this channel (click again to restore)")
            }

            if setting.isVisible {
                VStack(spacing: 4) {
                    sliderRow(
                        label: "Min",
                        value: Binding(
                            get: { Double(setting.minLevel) },
                            set: { v in
                                setting.minLevel = Float(min(v, Double(setting.maxLevel) - 0.02))
                                onChange()
                            }
                        ),
                        range: 0...0.95,
                        format: "\(Int((setting.minLevel * 100).rounded()))%"
                    )

                    sliderRow(
                        label: "Max",
                        value: Binding(
                            get: { Double(setting.maxLevel) },
                            set: { v in
                                setting.maxLevel = Float(max(v, Double(setting.minLevel) + 0.02))
                                onChange()
                            }
                        ),
                        range: 0.05...1.0,
                        format: "\(Int((setting.maxLevel * 100).rounded()))%"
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
        .padding(10)
        .background(Color.primary.opacity(setting.isVisible ? 0.055 : 0.025), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(setting.isVisible ? swiftUIColor.opacity(0.35) : Color.clear, lineWidth: 1)
        )
    }

    private var swiftUIColor: Color {
        Color(red: Double(setting.color.x), green: Double(setting.color.y), blue: Double(setting.color.z))
    }

    private func sliderRow(label: LocalizedStringKey, value: Binding<Double>, range: ClosedRange<Double>, format: String) -> some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(width: 24, alignment: .leading)
            Slider(value: value, in: range)
                .controlSize(.mini)
            Text(format)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 34, alignment: .trailing)
        }
    }
}
