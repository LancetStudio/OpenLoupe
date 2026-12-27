import SwiftUI

/// Shared design tokens for OpenLoupe's native desktop chrome & high-legibility frosted HUD surfaces.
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

    #if os(macOS)
    static let background = Color(nsColor: .windowBackgroundColor)
    static let minimumButtonEdge: CGFloat = 0
    /// Genuine macOS system accent color for switches, overriding root monochrome `.tint(.primary)`.
    static let switchTint = Color(nsColor: .controlAccentColor)
    #else
    static let background = Color(uiColor: .systemBackground)
    static let minimumButtonEdge: CGFloat = 44
    /// Native iOS switch green, overriding root monochrome `.tint(.primary)` so Dark Mode switches stay high-contrast.
    static let switchTint = Color(uiColor: .systemGreen)
    #endif
    static let primaryTint: Color = .accentColor

    /// Contrast-safe secondary label color (>= 6.5:1 on both white & black surfaces, >= 5.5:1 on cards).
    static func secondaryText(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? Color.white.opacity(0.74) : Color.black.opacity(0.66)
    }
}

extension View {
    func loupeIconStyle() -> some View {
        symbolRenderingMode(.monochrome)
    }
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
                Color.primary.opacity(contrast == .increased ? 0.30 : 0.11),
                lineWidth: contrast == .increased ? 1.0 : 0.75
            )
        )
        .clipShape(shape)
    }
}

// MARK: - Floating Frosted HUD Surfaces (High-Legibility & Accessibility-Aware)

private struct FloatingGlassCapsuleModifier: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let strokeOpacity: Double = {
            if reduceTransparency {
                return contrast == .increased ? 0.45 : 0.22
            }
            if contrast == .increased {
                return 0.40
            }
            return colorScheme == .dark ? 0.18 : 0.13
        }()

        let tintOpacity: Double = colorScheme == .dark ? 0.78 : 0.86

        content
            .background {
                if reduceTransparency {
                    Capsule().fill(OpenLoupeDesign.background)
                } else {
                    Capsule().fill(.thickMaterial)
                    Capsule().fill(OpenLoupeDesign.background.opacity(tintOpacity))
                }
            }
            .overlay(
                Capsule().strokeBorder(
                    Color.primary.opacity(strokeOpacity),
                    lineWidth: (contrast == .increased || reduceTransparency) ? 1.0 : 0.75
                )
            )
            .shadow(
                color: .black.opacity(colorScheme == .dark ? 0.42 : 0.20),
                radius: 12,
                y: 4
            )
    }
}

private struct FloatingGlassCardModifier: ViewModifier {
    let cornerRadius: CGFloat
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var colorScheme

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    }

    func body(content: Content) -> some View {
        let strokeOpacity: Double = {
            if reduceTransparency {
                return contrast == .increased ? 0.45 : 0.22
            }
            if contrast == .increased {
                return 0.40
            }
            return colorScheme == .dark ? 0.18 : 0.13
        }()

        let tintOpacity: Double = colorScheme == .dark ? 0.80 : 0.88

        content
            .background {
                if reduceTransparency {
                    shape.fill(OpenLoupeDesign.background)
                } else {
                    shape.fill(.thickMaterial)
                    shape.fill(OpenLoupeDesign.background.opacity(tintOpacity))
                }
            }
            .overlay(
                shape.strokeBorder(
                    Color.primary.opacity(strokeOpacity),
                    lineWidth: (contrast == .increased || reduceTransparency) ? 1.0 : 0.75
                )
            )
            .shadow(
                color: .black.opacity(colorScheme == .dark ? 0.44 : 0.22),
                radius: 16,
                y: 5
            )
    }
}

extension View {
    func workspaceSectionCard(padding: CGFloat = OpenLoupeDesign.cardPadding) -> some View {
        modifier(WorkspaceSectionCardModifier(padding: padding))
    }

    func floatingGlassCapsule() -> some View {
        modifier(FloatingGlassCapsuleModifier())
    }

    func floatingGlassCard(cornerRadius: CGFloat = OpenLoupeDesign.floatingCardCornerRadius) -> some View {
        modifier(FloatingGlassCardModifier(cornerRadius: cornerRadius))
    }
}

// MARK: - Native Action Buttons (Adaptive Contrast & Focus Rings)

struct ProminentCapsuleActionModifier: ViewModifier {
    @Environment(\.dynamicTypeSize) private var typeSize
    var controlSize: ControlSize = .large
    var expandWidth: Bool = false

    func body(content: Content) -> some View {
        content
            .frame(maxWidth: expandWidth ? .infinity : nil)
            .buttonStyle(.borderedProminent)
            .controlSize(controlSize)
            .buttonBorderShape(typeSize.isAccessibilitySize ? .roundedRectangle(radius: 14) : .capsule)
            .tint(OpenLoupeDesign.primaryTint)
    }
}

struct SoftCapsuleActionModifier: ViewModifier {
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.isEnabled) private var isEnabled
    var controlSize: ControlSize = .large
    var expandWidth: Bool = false

    func body(content: Content) -> some View {
        content
            .frame(maxWidth: expandWidth ? .infinity : nil)
            .foregroundStyle(isEnabled ? Color.primary : Color.secondary)
            .buttonStyle(.bordered)
            .controlSize(controlSize)
            .buttonBorderShape(typeSize.isAccessibilitySize ? .roundedRectangle(radius: 14) : .capsule)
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
            minWidth: max(minWidth, OpenLoupeDesign.minimumButtonEdge),
            minHeight: max(minHeight, OpenLoupeDesign.minimumButtonEdge),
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
        #if os(macOS)
        @Environment(\.accessibilityShowBorders) private var showBorders
        #else
        private let showBorders = false
        #endif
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
            if isActive { return (contrast == .increased || showBorders) ? 0.85 : 0.40 }
            if showBorders { return effectiveHovered ? 0.50 : 0.32 }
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
                        lineWidth: (contrast == .increased || showBorders) ? 1.0 : 0.75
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
        #if os(macOS)
        @Environment(\.accessibilityShowBorders) private var showBorders
        #else
        private let showBorders = false
        #endif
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

        private var borderOpacity: Double {
            if contrast == .increased || showBorders {
                return effectiveHovered ? 0.45 : 0.25
            }
            return effectiveHovered ? 0.10 : 0.0
        }

        var body: some View {
            configuration.label
                .frame(minHeight: OpenLoupeDesign.minimumButtonEdge)
                .background(shape.fill(Color.primary.opacity(backgroundOpacity)))
                .overlay(
                    shape.strokeBorder(
                        Color.primary.opacity(borderOpacity),
                        lineWidth: (contrast == .increased || showBorders) ? 1.0 : 0.5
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
