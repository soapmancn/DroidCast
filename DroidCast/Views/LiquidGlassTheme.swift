import SwiftUI

enum LiquidGlassPalette {
    static let accentCyan = Color(red: 0.38, green: 0.78, blue: 1.0)
    static let emerald = Color(red: 0.22, green: 0.84, blue: 0.49)
    static let primaryText = Color.white
    static let secondaryText = Color.white.opacity(0.58)
    static let tertiaryText = Color.white.opacity(0.36)
    static let danger = Color(red: 1.0, green: 0.42, blue: 0.42)
}

/// Obsidian-midnight backdrop with subtle sapphire/cyan/indigo ambient blooms
/// so smoked Liquid Glass surfaces catch realistic optical refraction.
struct LiquidGlassBackground: View {
    @State private var drift = false

    var body: some View {
        GeometryReader { geo in
            ZStack {
                LinearGradient(
                    colors: [
                        Color(red: 0.027, green: 0.039, blue: 0.071),
                        Color(red: 0.043, green: 0.063, blue: 0.114),
                        Color(red: 0.027, green: 0.039, blue: 0.063)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )

                // Top-left sapphire light bloom
                RadialGradient(
                    colors: [
                        Color(red: 0.145, green: 0.388, blue: 0.922).opacity(0.36),
                        .clear
                    ],
                    center: .center,
                    startRadius: 10,
                    endRadius: max(geo.size.width, 320) * 0.78
                )
                .frame(width: geo.size.width * 1.15, height: geo.size.width * 1.15)
                .position(
                    x: geo.size.width * (drift ? 0.26 : 0.16),
                    y: geo.size.height * (drift ? 0.14 : 0.20)
                )
                .blur(radius: 26)

                // Mid-right cool cyan aura
                RadialGradient(
                    colors: [
                        Color(red: 0.220, green: 0.741, blue: 0.973).opacity(0.20),
                        .clear
                    ],
                    center: .center,
                    startRadius: 10,
                    endRadius: max(geo.size.width, 300) * 0.72
                )
                .frame(width: geo.size.width * 1.05, height: geo.size.width * 1.05)
                .position(
                    x: geo.size.width * (drift ? 0.80 : 0.90),
                    y: geo.size.height * (drift ? 0.44 : 0.52)
                )
                .blur(radius: 30)

                // Bottom-left deep indigo bloom
                RadialGradient(
                    colors: [
                        Color(red: 0.388, green: 0.400, blue: 0.945).opacity(0.22),
                        .clear
                    ],
                    center: .center,
                    startRadius: 10,
                    endRadius: max(geo.size.width, 320) * 0.82
                )
                .frame(width: geo.size.width * 1.2, height: geo.size.width * 1.2)
                .position(
                    x: geo.size.width * (drift ? 0.34 : 0.22),
                    y: geo.size.height * (drift ? 0.84 : 0.78)
                )
                .blur(radius: 32)
            }
        }
        .ignoresSafeArea()
        .onAppear {
            withAnimation(.easeInOut(duration: 14).repeatForever(autoreverses: true)) {
                drift = true
            }
        }
    }
}

private struct LiquidGlassCardModifier: ViewModifier {
    let cornerRadius: CGFloat

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background {
                ZStack {
                    shape.fill(.ultraThinMaterial)
                    shape.fill(
                        LinearGradient(
                            colors: [
                                .white.opacity(0.11),
                                .white.opacity(0.03),
                                .white.opacity(0.06)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                }
            }
            .overlay {
                shape.strokeBorder(
                    LinearGradient(
                        colors: [
                            .white.opacity(0.34),
                            .white.opacity(0.10),
                            .white.opacity(0.04),
                            .white.opacity(0.18)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.85
                )
            }
            .clipShape(shape)
            .shadow(color: .black.opacity(0.42), radius: 18, x: 0, y: 10)
    }
}

private struct LiquidGlassCapsuleModifier: ViewModifier {
    let prominent: Bool

    func body(content: Content) -> some View {
        let shape = Capsule()
        content
            .background {
                ZStack {
                    shape.fill(.ultraThinMaterial)
                    shape.fill(
                        LinearGradient(
                            colors: [
                                .white.opacity(prominent ? 0.20 : 0.14),
                                .white.opacity(prominent ? 0.09 : 0.05)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                }
            }
            .overlay {
                shape.strokeBorder(
                    LinearGradient(
                        colors: [
                            .white.opacity(prominent ? 0.44 : 0.38),
                            .white.opacity(0.09),
                            .white.opacity(0.22)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.8
                )
            }
            .clipShape(shape)
            .shadow(color: .black.opacity(0.36), radius: 12, x: 0, y: 6)
    }
}

private struct LiquidGlassCircleModifier: ViewModifier {
    func body(content: Content) -> some View {
        let shape = Circle()
        content
            .background {
                ZStack {
                    shape.fill(.ultraThinMaterial)
                    shape.fill(
                        LinearGradient(
                            colors: [
                                .white.opacity(0.15),
                                .white.opacity(0.05)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                }
            }
            .overlay {
                shape.strokeBorder(
                    LinearGradient(
                        colors: [
                            .white.opacity(0.38),
                            .white.opacity(0.10),
                            .white.opacity(0.22)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.8
                )
            }
            .clipShape(shape)
            .shadow(color: .black.opacity(0.36), radius: 12, x: 0, y: 6)
    }
}

extension View {
    func liquidGlassCard(cornerRadius: CGFloat = 24) -> some View {
        modifier(LiquidGlassCardModifier(cornerRadius: cornerRadius))
    }

    func liquidGlassCapsule(prominent: Bool = false) -> some View {
        modifier(LiquidGlassCapsuleModifier(prominent: prominent))
    }

    func liquidGlassCircle() -> some View {
        modifier(LiquidGlassCircleModifier())
    }
}

struct LiquidGlassSectionHeader<Trailing: View>: View {
    let title: String
    @ViewBuilder let trailing: Trailing

    init(_ title: String, @ViewBuilder trailing: () -> Trailing = { EmptyView() }) {
        self.title = title
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(LiquidGlassPalette.secondaryText)
            trailing
            Spacer()
        }
        .padding(.horizontal, 6)
    }
}

struct LiquidGlassDivider: View {
    var body: some View {
        Rectangle()
            .fill(.white.opacity(0.09))
            .frame(height: 0.5)
    }
}

struct LiquidGlassPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.975 : 1.0)
            .opacity(configuration.isPressed ? 0.88 : 1.0)
            .animation(.easeOut(duration: 0.16), value: configuration.isPressed)
    }
}

struct LiquidGlassSheetHeader: View {
    let title: String
    var leadingTitle: String? = nil
    var leadingAction: (() -> Void)? = nil
    var trailingTitle: String? = nil
    var trailingDisabled: Bool = false
    var trailingProminent: Bool = false
    var trailingAction: (() -> Void)? = nil

    var body: some View {
        ZStack {
            Text(title)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(LiquidGlassPalette.primaryText)
                .lineLimit(1)
                .padding(.horizontal, 84)

            HStack {
                if let leadingTitle, let leadingAction {
                    Button(action: leadingAction) {
                        Text(leadingTitle)
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(LiquidGlassPalette.primaryText.opacity(0.9))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .liquidGlassCapsule()
                    }
                    .buttonStyle(LiquidGlassPressStyle())
                }
                Spacer()
                if let trailingTitle, let trailingAction {
                    Button(action: trailingAction) {
                        Text(trailingTitle)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(
                                trailingDisabled
                                    ? LiquidGlassPalette.tertiaryText
                                    : (trailingProminent ? LiquidGlassPalette.accentCyan : LiquidGlassPalette.primaryText)
                            )
                            .padding(.horizontal, 15)
                            .padding(.vertical, 8)
                            .liquidGlassCapsule(prominent: trailingProminent && !trailingDisabled)
                    }
                    .buttonStyle(LiquidGlassPressStyle())
                    .disabled(trailingDisabled)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 16)
        .padding(.bottom, 12)
    }
}

struct LiquidGlassInputRow<Field: View>: View {
    let label: String
    @ViewBuilder let field: Field

    init(_ label: String, @ViewBuilder field: () -> Field) {
        self.label = label
        self.field = field()
    }

    var body: some View {
        HStack(spacing: 12) {
            Text(label)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(LiquidGlassPalette.primaryText)
            Spacer(minLength: 8)
            field
                .font(.system(size: 15))
                .foregroundStyle(LiquidGlassPalette.primaryText)
                .multilineTextAlignment(.trailing)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }
}
