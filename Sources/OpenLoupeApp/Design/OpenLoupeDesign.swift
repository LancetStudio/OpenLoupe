import SwiftUI

/// Unified macOS design tokens for OpenLoupe's borderless card & Liquid Glass aesthetic.
enum OpenLoupeDesign {
    static let workspaceTitleFont: Font = .title2.weight(.bold)
    static let sectionTitleFont: Font = .headline
    static let rowTitleFont: Font = .body
    static let rowDetailFont: Font = .footnote

    static let workspaceCardCornerRadius: CGFloat = 20
    static let rowHighlightCornerRadius: CGFloat = 12
    static let floatingCardCornerRadius: CGFloat = 20
    static let sectionSpacing: CGFloat = 16
    static let pageContentInset: CGFloat = 16
    static let cardPadding: CGFloat = 16
    static let sheetContentInset: CGFloat = 24
    static let formMaxWidth: CGFloat = 680

    static let primaryTint: Color = .accentColor
    static let enabledSwitchTint: Color = .green
}

// MARK: - Borderless Content Section Card

struct WorkspaceSectionCardModifier: ViewModifier {
    let padding: CGFloat

    private var shape: RoundedRectangle {
        RoundedRectangle(
            cornerRadius: OpenLoupeDesign.workspaceCardCornerRadius,
            style: .continuous
        )
    }

    func body(content: Content) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            content
        }
        .padding(padding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: shape)
        .clipShape(shape)
    }
}

extension View {
    func workspaceSectionCard(padding: CGFloat = OpenLoupeDesign.cardPadding) -> some View {
        modifier(WorkspaceSectionCardModifier(padding: padding))
    }

    @ViewBuilder
    func floatingGlassCapsule(interactive: Bool = true) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            self.glassEffect(interactive ? .regular.interactive() : .regular, in: Capsule())
        } else {
            self
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().stroke(Color.primary.opacity(0.10), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.14), radius: 10, y: 3)
        }
        #else
        self
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().stroke(Color.primary.opacity(0.10), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.14), radius: 10, y: 3)
        #endif
    }

    @ViewBuilder
    func floatingGlassCard(cornerRadius: CGFloat = OpenLoupeDesign.floatingCardCornerRadius) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            self.glassEffect(.regular, in: shape)
        } else {
            self
                .background(.regularMaterial, in: shape)
                .overlay(shape.stroke(Color.primary.opacity(0.10), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.14), radius: 10, y: 3)
        }
        #else
        self
            .background(.regularMaterial, in: shape)
            .overlay(shape.stroke(Color.primary.opacity(0.10), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.14), radius: 10, y: 3)
        #endif
    }
}

// MARK: - Capsule Action Buttons (Native Prominent + Soft Neutral Pill)

struct ProminentCapsuleActionModifier: ViewModifier {
    var controlSize: ControlSize = .large

    @ViewBuilder
    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            content
                .controlSize(controlSize)
                .buttonBorderShape(.capsule)
                .buttonStyle(.glassProminent)
        } else {
            content
                .controlSize(controlSize)
                .buttonBorderShape(.capsule)
                .buttonStyle(.borderedProminent)
        }
        #else
        content
            .controlSize(controlSize)
            .buttonBorderShape(.capsule)
            .buttonStyle(.borderedProminent)
        #endif
    }
}

extension View {
    func prominentCapsuleActionButton(controlSize: ControlSize = .large) -> some View {
        modifier(ProminentCapsuleActionModifier(controlSize: controlSize))
    }
}

struct ProminentCapsuleButtonStyle: ButtonStyle {
    var tint: Color = OpenLoupeDesign.primaryTint
    var height: CGFloat = 40
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .padding(.horizontal, 16)
            .background(Capsule().fill(tint))
            .contentShape(Capsule())
            .opacity(isEnabled ? (configuration.isPressed ? 0.84 : 1.0) : 0.45)
            .scaleEffect(configuration.isPressed ? 0.99 : 1.0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

struct SoftCapsuleButtonStyle: ButtonStyle {
    var height: CGFloat = 36
    var isActive: Bool = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.medium))
            .foregroundStyle(isActive ? .white : .primary)
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .padding(.horizontal, 14)
            .background(
                Capsule().fill(
                    isActive
                        ? AnyShapeStyle(OpenLoupeDesign.primaryTint)
                        : AnyShapeStyle(Color.primary.opacity(configuration.isPressed ? 0.11 : 0.065))
                )
            )
            .contentShape(Capsule())
            .opacity(isEnabled ? 1.0 : 0.45)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

// MARK: - Capsule Segmented Control

struct CapsuleSegmentedControl<Selection: Hashable & Identifiable>: View {
    let options: [(Selection, LocalizedStringKey)]
    @Binding var selection: Selection

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.0.id) { item, title in
                let selected = (item == selection)
                Button {
                    withAnimation(.easeOut(duration: 0.16)) {
                        selection = item
                    }
                } label: {
                    Text(title)
                        .font(.subheadline.weight(selected ? .semibold : .medium))
                        .foregroundStyle(selected ? .white : .primary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 30)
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
        .padding(3)
        .background(Capsule().fill(Color.primary.opacity(0.06)))
    }
}
