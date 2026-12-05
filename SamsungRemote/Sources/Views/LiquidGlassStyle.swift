import SwiftUI

enum GlassPalette {
    static let canvasTop = Color(red: 0.035, green: 0.043, blue: 0.067)
    static let canvasBottom = Color(red: 0.015, green: 0.018, blue: 0.028)
    static let surfaceTint = Color.white.opacity(0.055)
    static let surfaceElevated = Color.white.opacity(0.095)
    static let accentCyan = Color(red: 0.32, green: 0.76, blue: 1.0)
    static let onlineGreen = Color(red: 0.24, green: 0.89, blue: 0.57)
    static let warningAmber = Color(red: 1.0, green: 0.74, blue: 0.28)
    static let dangerRose = Color(red: 1.0, green: 0.36, blue: 0.42)

    static let specularStroke = LinearGradient(
        colors: [
            Color.white.opacity(0.32),
            Color.white.opacity(0.09),
            Color.white.opacity(0.04),
            Color.white.opacity(0.18)
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    static let topGlint = LinearGradient(
        colors: [
            Color.white.opacity(0.14),
            Color.white.opacity(0.02),
            Color.clear
        ],
        startPoint: .top,
        endPoint: .bottom
    )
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
                    .strokeBorder(GlassPalette.specularStroke, lineWidth: 1)
                    .opacity(strokeOpacity)
            }
            .shadow(color: Color.black.opacity(0.42), radius: shadowRadius, x: 0, y: shadowRadius * 0.55)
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
        pressedTint: Color = Color.white.opacity(0.16),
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
                strokeOpacity: configuration.isPressed ? min(strokeOpacity * 1.4, 1.0) : strokeOpacity,
                shadowRadius: configuration.isPressed ? 6 : 12
            )
            .scaleEffect(configuration.isPressed ? 0.935 : 1.0)
            .animation(.spring(response: 0.2, dampingFraction: 0.72), value: configuration.isPressed)
    }
}

/// Tactile button supporting single taps and continuous press-and-hold auto-repeat (Volume, Channel, D-Pad).
struct RepeatableGlassControl<Label: View, S: Shape>: View {
    let shape: S
    let showGlassChrome: Bool
    let accessibilityLabel: String
    let action: () -> Void
    @ViewBuilder let label: () -> Label

    @State private var isPressed: Bool = false
    @State private var repeatTask: Task<Void, Never>?

    init(
        shape: S,
        showGlassChrome: Bool = true,
        accessibilityLabel: String,
        action: @escaping () -> Void,
        @ViewBuilder label: @escaping () -> Label
    ) {
        self.shape = shape
        self.showGlassChrome = showGlassChrome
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
                        shape.fill(isPressed ? Color.white.opacity(0.18) : GlassPalette.surfaceTint)
                    }
                } else {
                    shape.fill(isPressed ? Color.white.opacity(0.14) : Color.clear)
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

    private var glowColor: Color {
        switch status {
        case .connected:
            return GlassPalette.accentCyan.opacity(0.22)
        case .awaitingApproval, .wakingUp, .reconnecting:
            return GlassPalette.warningAmber.opacity(0.19)
        case .unauthorized:
            return GlassPalette.dangerRose.opacity(0.20)
        case .connecting:
            return GlassPalette.accentCyan.opacity(0.12)
        case .disconnected:
            return Color(red: 0.35, green: 0.45, blue: 0.72).opacity(0.12)
        }
    }

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [GlassPalette.canvasTop, GlassPalette.canvasBottom],
                startPoint: .top,
                endPoint: .bottom
            )

            RadialGradient(
                colors: [glowColor, Color.clear],
                center: UnitPoint(x: 0.5, y: 0.08),
                startRadius: 20,
                endRadius: 340
            )
            .animation(.easeInOut(duration: 0.65), value: status)

            RadialGradient(
                colors: [Color.white.opacity(0.035), Color.clear],
                center: UnitPoint(x: 0.85, y: 0.82),
                startRadius: 10,
                endRadius: 280
            )
        }
        .ignoresSafeArea()
    }
}
