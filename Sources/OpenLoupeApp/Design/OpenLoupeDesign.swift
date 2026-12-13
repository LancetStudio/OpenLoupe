import SwiftUI

/// Unified macOS design tokens for OpenLoupe's native desktop chrome & Liquid Glass surfaces.
enum OpenLoupeDesign {
    static let workspaceTitleFont: Font = .title2.weight(.bold)
    static let sectionTitleFont: Font = .headline
    static let rowTitleFont: Font = .body
    static let rowDetailFont: Font = .footnote

    static let workspaceCardCornerRadius: CGFloat = 14
    static let rowHighlightCornerRadius: CGFloat = 10
    static let floatingCardCornerRadius: CGFloat = 18
    static let sectionSpacing: CGFloat = 14
    static let pageContentInset: CGFloat = 14
    static let cardPadding: CGFloat = 14
    static let sheetContentInset: CGFloat = 22
    static let formMaxWidth: CGFloat = 660

    static let primaryTint: Color = .accentColor
    static let enabledSwitchTint: Color = .green
}

// MARK: - Content Section Card (Contrast-Aware)

struct WorkspaceSectionCardModifier: ViewModifier {
    let padding: CGFloat
    @Environment(\.colorSchemeContrast) private var contrast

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
        .overlay(
            shape.strokeBorder(
                Color.primary.opacity(contrast == .increased ? 0.30 : 0.08),
                lineWidth: contrast == .increased ? 1.0 : 0.5
            )
        )
        .clipShape(shape)
    }
}

// MARK: - Floating Liquid Glass Surfaces (Accessibility-Aware)

private struct FloatingGlassCapsuleModifier: ViewModifier {
    let interactive: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background(.windowBackground, in: Capsule())
                .overlay(
                    Capsule().strokeBorder(
                        Color.primary.opacity(contrast == .increased ? 0.45 : 0.22),
                        lineWidth: contrast == .increased ? 1.25 : 0.75
                    )
                )
                .shadow(color: .black.opacity(0.16), radius: 8, y: 2)
        } else {
            #if compiler(>=6.2)
            if #available(macOS 26.0, *) {
                content
                    .glassEffect(interactive ? .regular.interactive() : .regular, in: Capsule())
                    .overlay(
                        Capsule().strokeBorder(
                            Color.primary.opacity(contrast == .increased ? 0.38 : 0.0),
                            lineWidth: contrast == .increased ? 1.0 : 0.0
                        )
                    )
            } else {
                fallbackGlass(content)
            }
            #else
            fallbackGlass(content)
            #endif
        }
    }

    private func fallbackGlass(_ content: Content) -> some View {
        content
            .background(.regularMaterial, in: Capsule())
            .overlay(
                Capsule().strokeBorder(
                    Color.primary.opacity(contrast == .increased ? 0.38 : 0.12),
                    lineWidth: contrast == .increased ? 1.0 : 0.5
                )
            )
            .shadow(color: .black.opacity(0.14), radius: 10, y: 3)
    }
}

private struct FloatingGlassCardModifier: ViewModifier {
    let cornerRadius: CGFloat
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    }

    func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background(.windowBackground, in: shape)
                .overlay(
                    shape.strokeBorder(
                        Color.primary.opacity(contrast == .increased ? 0.45 : 0.22),
                        lineWidth: contrast == .increased ? 1.25 : 0.75
                    )
                )
                .shadow(color: .black.opacity(0.16), radius: 8, y: 2)
        } else {
            #if compiler(>=6.2)
            if #available(macOS 26.0, *) {
                content
                    .glassEffect(.regular, in: shape)
                    .overlay(
                        shape.strokeBorder(
                            Color.primary.opacity(contrast == .increased ? 0.38 : 0.0),
                            lineWidth: contrast == .increased ? 1.0 : 0.0
                        )
                    )
            } else {
                fallbackGlass(content)
            }
            #else
            fallbackGlass(content)
            #endif
        }
    }

    private func fallbackGlass(_ content: Content) -> some View {
        content
            .background(.regularMaterial, in: shape)
            .overlay(
                shape.strokeBorder(
                    Color.primary.opacity(contrast == .increased ? 0.38 : 0.12),
                    lineWidth: contrast == .increased ? 1.0 : 0.5
                )
            )
            .shadow(color: .black.opacity(0.14), radius: 10, y: 3)
    }
}

/// Groups nearby floating Liquid Glass views into a single `GlassEffectContainer` on macOS 26+.
struct GlassGroupContainer<Content: View>: View {
    let spacing: CGFloat
    @ViewBuilder let content: () -> Content

    init(spacing: CGFloat = 12, @ViewBuilder content: @escaping () -> Content) {
        self.spacing = spacing
        self.content = content
    }

    var body: some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content()
            }
        } else {
            content()
        }
        #else
        content()
        #endif
    }
}

extension View {
    func workspaceSectionCard(padding: CGFloat = OpenLoupeDesign.cardPadding) -> some View {
        modifier(WorkspaceSectionCardModifier(padding: padding))
    }

    func floatingGlassCapsule(interactive: Bool = true) -> some View {
        modifier(FloatingGlassCapsuleModifier(interactive: interactive))
    }

    func floatingGlassCard(cornerRadius: CGFloat = OpenLoupeDesign.floatingCardCornerRadius) -> some View {
        modifier(FloatingGlassCardModifier(cornerRadius: cornerRadius))
    }
}

// MARK: - Native Action Buttons (Auto-Adapts to Accent Color, Contrast & Focus Rings)

struct ProminentCapsuleActionModifier: ViewModifier {
    var controlSize: ControlSize = .large
    var expandWidth: Bool = false

    func body(content: Content) -> some View {
        content
            .frame(maxWidth: expandWidth ? .infinity : nil)
            .buttonStyle(.borderedProminent)
            .controlSize(controlSize)
            .buttonBorderShape(.capsule)
            .tint(OpenLoupeDesign.primaryTint)
    }
}

struct SoftCapsuleActionModifier: ViewModifier {
    var controlSize: ControlSize = .large
    var expandWidth: Bool = false

    func body(content: Content) -> some View {
        content
            .frame(maxWidth: expandWidth ? .infinity : nil)
            .buttonStyle(.bordered)
            .controlSize(controlSize)
            .buttonBorderShape(.capsule)
    }
}

extension View {
    func prominentCapsuleActionButton(
        controlSize: ControlSize = .large,
        expandWidth: Bool = false
    ) -> some View {
        modifier(ProminentCapsuleActionModifier(controlSize: controlSize, expandWidth: expandWidth))
    }

    func softCapsuleActionButton(
        controlSize: ControlSize = .large,
        expandWidth: Bool = false
    ) -> some View {
        modifier(SoftCapsuleActionModifier(controlSize: controlSize, expandWidth: expandWidth))
    }
}

// MARK: - Desktop Interactive Button Styles (Hover, Press, Contrast & Minimum Hit Regions)

/// Circular/pill icon button for HUD bars, inspector rows, and floating controls.
/// Always provides hover state, press feedback, contrast-aware border, and >= 24 pt hit target.
struct InteractiveIconButtonStyle: ButtonStyle {
    var minWidth: CGFloat = 28
    var minHeight: CGFloat = 28
    var showsRestingFill: Bool = false
    var isActive: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        InteractiveIconButtonBody(
            configuration: configuration,
            minWidth: minWidth,
            minHeight: minHeight,
            showsRestingFill: showsRestingFill,
            isActive: isActive
        )
    }

    private struct InteractiveIconButtonBody: View {
        let configuration: Configuration
        let minWidth: CGFloat
        let minHeight: CGFloat
        let showsRestingFill: Bool
        let isActive: Bool

        @State private var isHovered = false
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.colorSchemeContrast) private var contrast
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        private var effectiveHovered: Bool { isEnabled && isHovered }
        private var effectivePressed: Bool { isEnabled && configuration.isPressed }

        private var fillStyle: Color {
            if isActive {
                if effectivePressed { return OpenLoupeDesign.primaryTint.opacity(0.28) }
                if effectiveHovered { return OpenLoupeDesign.primaryTint.opacity(0.22) }
                return OpenLoupeDesign.primaryTint.opacity(0.16)
            }
            if effectivePressed { return Color.primary.opacity(0.16) }
            if effectiveHovered { return Color.primary.opacity(0.10) }
            if showsRestingFill { return Color.primary.opacity(0.06) }
            return .clear
        }

        private var borderOpacity: Double {
            if isActive { return contrast == .increased ? 0.85 : 0.40 }
            if contrast == .increased && (effectiveHovered || showsRestingFill) { return 0.35 }
            return 0
        }

        var body: some View {
            configuration.label
                .frame(minWidth: minWidth, minHeight: minHeight)
                .background(Capsule().fill(fillStyle))
                .overlay(
                    Capsule().strokeBorder(
                        isActive ? OpenLoupeDesign.primaryTint.opacity(borderOpacity) : Color.primary.opacity(borderOpacity),
                        lineWidth: contrast == .increased ? 1.0 : 0.75
                    )
                )
                .contentShape(Capsule())
                .opacity(isEnabled ? 1.0 : 0.45)
                .scaleEffect((!reduceMotion && effectivePressed) ? 0.96 : 1.0)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: effectivePressed)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: effectiveHovered)
                .onHover { hovering in
                    isHovered = hovering
                }
        }
    }
}

/// Interactive row style for list-like clickable cards (e.g., Welcome Recent Slides, color popover items).
struct InteractiveRowButtonStyle: ButtonStyle {
    var cornerRadius: CGFloat = OpenLoupeDesign.rowHighlightCornerRadius
    var showsRestingFill: Bool = true

    func makeBody(configuration: Configuration) -> some View {
        InteractiveRowButtonBody(
            configuration: configuration,
            cornerRadius: cornerRadius,
            showsRestingFill: showsRestingFill
        )
    }

    private struct InteractiveRowButtonBody: View {
        let configuration: Configuration
        let cornerRadius: CGFloat
        let showsRestingFill: Bool

        @State private var isHovered = false
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.colorSchemeContrast) private var contrast
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        private var shape: RoundedRectangle {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        }

        private var effectiveHovered: Bool { isEnabled && isHovered }
        private var effectivePressed: Bool { isEnabled && configuration.isPressed }

        private var backgroundOpacity: Double {
            if effectivePressed { return 0.13 }
            if effectiveHovered { return 0.085 }
            return showsRestingFill ? 0.04 : 0.0
        }

        var body: some View {
            configuration.label
                .background(shape.fill(Color.primary.opacity(backgroundOpacity)))
                .overlay(
                    shape.strokeBorder(
                        Color.primary.opacity(contrast == .increased ? (effectiveHovered ? 0.40 : 0.20) : (effectiveHovered ? 0.10 : 0.0)),
                        lineWidth: contrast == .increased ? 1.0 : 0.5
                    )
                )
                .contentShape(shape)
                .opacity(isEnabled ? 1.0 : 0.45)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: effectiveHovered)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.08), value: effectivePressed)
                .onHover { hovering in
                    isHovered = hovering
                }
        }
    }
}
