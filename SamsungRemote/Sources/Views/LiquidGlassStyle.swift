import SwiftUI

enum GlassPalette {
    static var canvasTop: Color { Color(red: 0.028, green: 0.036, blue: 0.064) }
    static var canvasMid: Color { Color(red: 0.018, green: 0.022, blue: 0.038) }
    static var canvasBottom: Color { Color(red: 0.008, green: 0.010, blue: 0.018) }

    static var surfaceTint: Color { Color.white.opacity(0.055) }
    static var surfaceElevated: Color { Color.white.opacity(0.105) }
    static var accentCyan: Color { Color(red: 0.31, green: 0.78, blue: 1.0) }
    static var accentIndigo: Color { Color(red: 0.38, green: 0.44, blue: 0.98) }
    static var onlineGreen: Color { Color(red: 0.24, green: 0.90, blue: 0.58) }
    static var warningAmber: Color { Color(red: 1.0, green: 0.74, blue: 0.28) }
    static var dangerRose: Color { Color(red: 1.0, green: 0.36, blue: 0.44) }

    static var specularStroke: LinearGradient {
        LinearGradient(
            colors: [
                Color.white.opacity(0.44),
                Color.white.opacity(0.11),
                Color.white.opacity(0.03),
                Color.white.opacity(0.22)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    static var topGlint: LinearGradient {
        LinearGradient(
            colors: [
                Color.white.opacity(0.17),
                Color.white.opacity(0.035),
                Color.clear
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }
}

/// SDK-safe Liquid Glass surface built with native SwiftUI materials, specular edge gradients, and depth shadows.
struct LiquidGlassSurfaceModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    let tint: Color
    let strokeOpacity: Double
    let shadowRadius: CGFloat

    func body(content: Content) -> some View {
        content
            .background {
                ZStack {
                    shape.fill(.ultraThinMaterial)
                    shape.fill(tint)
                    shape.fill(GlassPalette.topGlint)
                }
            }
            .overlay {
                shape
                    .strokeBorder(GlassPalette.specularStroke, lineWidth: 1.05)
                    .opacity(strokeOpacity)
            }
            .shadow(color: Color.black.opacity(0.48), radius: shadowRadius, x: 0, y: shadowRadius * 0.55)
    }
}

extension View {
    func liquidGlass<S: InsettableShape>(
        in shape: S,
        tint: Color = GlassPalette.surfaceTint,
        strokeOpacity: Double = 1.0,
        shadowRadius: CGFloat = 14
    ) -> some View {
        modifier(
            LiquidGlassSurfaceModifier(
                shape: shape,
                tint: tint,
                strokeOpacity: strokeOpacity,
                shadowRadius: shadowRadius
            )
        )
    }
}

struct LiquidGlassButtonStyle<S: InsettableShape>: ButtonStyle {
    let shape: S
    let tint: Color
    let pressedTint: Color
    let strokeOpacity: Double

    init(
        shape: S,
        tint: Color = GlassPalette.surfaceTint,
        pressedTint: Color = Color.white.opacity(0.18),
        strokeOpacity: Double = 1.0
    ) {
        self.shape = shape
        self.tint = tint
        self.pressedTint = pressedTint
        self.strokeOpacity = strokeOpacity
    }

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .contentShape(shape)
            .liquidGlass(
                in: shape,
                tint: configuration.isPressed ? pressedTint : tint,
                strokeOpacity: configuration.isPressed ? min(strokeOpacity * 1.45, 1.0) : strokeOpacity,
                shadowRadius: configuration.isPressed ? 6 : 13
            )
            .brightness(configuration.isPressed ? 0.05 : 0)
            .scaleEffect(configuration.isPressed ? 0.94 : 1.0)
            .animation(.spring(response: 0.2, dampingFraction: 0.72), value: configuration.isPressed)
    }
}

/// Tactile button supporting single taps and continuous press-and-hold auto-repeat (Volume, Channel, D-Pad).
struct RepeatableGlassControl<Label: View, S: Shape>: View {
    let shape: S
    let showGlassChrome: Bool
    let pressedColor: Color
    let accessibilityLabel: String
    let action: () -> Void
    @ViewBuilder let label: () -> Label

    @State private var isPressed: Bool = false
    @State private var repeatTask: Task<Void, Never>?

    init(
        shape: S,
        showGlassChrome: Bool = true,
        pressedColor: Color = Color.white.opacity(0.16),
        accessibilityLabel: String,
        action: @escaping () -> Void,
        @ViewBuilder label: @escaping () -> Label
    ) {
        self.shape = shape
        self.showGlassChrome = showGlassChrome
        self.pressedColor = pressedColor
        self.accessibilityLabel = accessibilityLabel
        self.action = action
        self.label = label
    }

    var body: some View {
        label()
            .contentShape(shape)
            .background {
                if showGlassChrome {
                    ZStack {
                        shape.fill(.ultraThinMaterial)
                        shape.fill(isPressed ? pressedColor : GlassPalette.surfaceTint)
                    }
                } else {
                    shape.fill(isPressed ? pressedColor : Color.clear)
                }
            }
            .overlay {
                if showGlassChrome {
                    shape
                        .stroke(GlassPalette.specularStroke, lineWidth: 1.6)
                        .clipShape(shape)
                }
            }
            .scaleEffect(isPressed ? 0.92 : 1.0)
            .animation(.spring(response: 0.18, dampingFraction: 0.72), value: isPressed)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard !isPressed else { return }
                        isPressed = true
                        action()
                        startRepeating()
                    }
                    .onEnded { _ in
                        stopRepeating()
                    }
            )
            .onDisappear {
                stopRepeating()
            }
            .accessibilityLabel(accessibilityLabel)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction {
                action()
            }
    }

    private func startRepeating() {
        repeatTask?.cancel()
        repeatTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(380))
            while !Task.isCancelled && isPressed {
                action()
                try? await Task.sleep(for: .milliseconds(120))
            }
        }
    }

    private func stopRepeating() {
        isPressed = false
        repeatTask?.cancel()
        repeatTask = nil
    }
}

struct AmbientBackdropView: View {
    let status: ConnectionStatus

    private var primaryGlow: Color {
        switch status {
        case .connected:
            return GlassPalette.accentCyan.opacity(0.24)
        case .awaitingApproval, .wakingUp, .reconnecting:
            return GlassPalette.warningAmber.opacity(0.22)
        case .unauthorized:
            return GlassPalette.dangerRose.opacity(0.22)
        case .connecting:
            return GlassPalette.accentCyan.opacity(0.15)
        case .disconnected:
            return Color(red: 0.32, green: 0.42, blue: 0.72).opacity(0.14)
        }
    }

    private var secondaryGlow: Color {
        switch status {
        case .connected:
            return GlassPalette.accentIndigo.opacity(0.18)
        case .awaitingApproval, .wakingUp, .reconnecting:
            return Color(red: 0.88, green: 0.44, blue: 0.20).opacity(0.14)
        case .unauthorized:
            return Color(red: 0.65, green: 0.15, blue: 0.35).opacity(0.14)
        default:
            return GlassPalette.accentIndigo.opacity(0.11)
        }
    }

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [GlassPalette.canvasTop, GlassPalette.canvasMid, GlassPalette.canvasBottom],
                startPoint: .top,
                endPoint: .bottom
            )

            // Top aurora bloom
            RadialGradient(
                colors: [primaryGlow, Color.clear],
                center: UnitPoint(x: 0.25, y: 0.06),
                startRadius: 24,
                endRadius: 360
            )
            .animation(.easeInOut(duration: 0.7), value: status)

            // Mid-lower refractive counter-orb
            RadialGradient(
                colors: [secondaryGlow, Color.clear],
                center: UnitPoint(x: 0.82, y: 0.54),
                startRadius: 20,
                endRadius: 320
            )
            .animation(.easeInOut(duration: 0.7), value: status)

            // Subtle bottom specular wash behind dock
            RadialGradient(
                colors: [GlassPalette.accentCyan.opacity(0.07), Color.clear],
                center: UnitPoint(x: 0.5, y: 0.96),
                startRadius: 10,
                endRadius: 260
            )
        }
        .ignoresSafeArea()
    }
}
