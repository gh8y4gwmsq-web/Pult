import SwiftUI
import UIKit

struct ControlPadView: View {
    @Binding var mode: NavigationInputMode
    let onKey: (RemoteKey, Bool) -> Void

    var body: some View {
        VStack(spacing: 12) {
            modeSwitcher

            ZStack {
                if mode == .dpad {
                    DPadRingView(onKey: onKey)
                        .transition(.scale(scale: 0.94).combined(with: .opacity))
                } else {
                    TouchTrackpadView(onKey: onKey)
                        .transition(.scale(scale: 0.96).combined(with: .opacity))
                }
            }
            .frame(height: 228)
            .animation(.spring(response: 0.32, dampingFraction: 0.82), value: mode)
        }
    }

    private var modeSwitcher: some View {
        HStack(spacing: 4) {
            ForEach(NavigationInputMode.allCases, id: \.self) { item in
                let isSelected = mode == item
                Button {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.8)) {
                        mode = item
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: item.iconName)
                            .font(.caption.weight(.semibold))
                        Text(item.title)
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(isSelected ? .white : .white.opacity(0.56))
                    .frame(maxWidth: .infinity)
                    .frame(height: 31)
                    .background {
                        if isSelected {
                            Capsule()
                                .fill(
                                    LinearGradient(
                                        colors: [
                                            Color.white.opacity(0.22),
                                            GlassPalette.accentCyan.opacity(0.14)
                                        ],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    )
                                )
                                .overlay {
                                    Capsule()
                                        .strokeBorder(GlassPalette.specularStroke, lineWidth: 0.9)
                                }
                        }
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .frame(width: 218)
        .liquidGlass(in: Capsule(), tint: Color.white.opacity(0.04), shadowRadius: 10)
    }
}

// MARK: - Circular Liquid Glass D-Pad

private struct DPadRingView: View {
    let onKey: (RemoteKey, Bool) -> Void

    var body: some View {
        ZStack {
            // Outer glass bezel
            Circle()
                .fill(.ultraThinMaterial)
                .overlay {
                    Circle().fill(
                        RadialGradient(
                            colors: [
                                Color.black.opacity(0.18),
                                Color.white.opacity(0.065),
                                Color.white.opacity(0.11)
                            ],
                            center: .center,
                            startRadius: 38,
                            endRadius: 114
                        )
                    )
                }
                .overlay {
                    Circle()
                        .strokeBorder(
                            AngularGradient(
                                colors: [
                                    Color.white.opacity(0.45),
                                    Color.white.opacity(0.08),
                                    GlassPalette.accentCyan.opacity(0.28),
                                    Color.white.opacity(0.07),
                                    Color.white.opacity(0.45)
                                ],
                                center: .center
                            ),
                            lineWidth: 1.25
                        )
                }
                .shadow(color: .black.opacity(0.55), radius: 24, x: 0, y: 12)

            // Recessed inner ring groove
            Circle()
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
                .frame(width: 114, height: 114)

            // Subtle cardinal tick marks
            ForEach(0..<4, id: \.self) { index in
                Capsule()
                    .fill(Color.white.opacity(0.14))
                    .frame(width: 14, height: 2)
                    .offset(x: 98)
                    .rotationEffect(.degrees(Double(index) * 90 + 45))
            }

            // Up
            RepeatableGlassControl(
                shape: Capsule(),
                showGlassChrome: false,
                pressedColor: GlassPalette.accentCyan.opacity(0.24),
                accessibilityLabel: "Вверх",
                action: { onKey(.up, false) }
            ) {
                Image(systemName: "chevron.up")
                    .font(.system(size: 19, weight: .bold))
                    .foregroundStyle(.white.opacity(0.92))
                    .frame(width: 86, height: 56)
            }
            .offset(y: -80)

            // Down
            RepeatableGlassControl(
                shape: Capsule(),
                showGlassChrome: false,
                pressedColor: GlassPalette.accentCyan.opacity(0.24),
                accessibilityLabel: "Вниз",
                action: { onKey(.down, false) }
            ) {
                Image(systemName: "chevron.down")
                    .font(.system(size: 19, weight: .bold))
                    .foregroundStyle(.white.opacity(0.92))
                    .frame(width: 86, height: 56)
            }
            .offset(y: 80)

            // Left
            RepeatableGlassControl(
                shape: Capsule(),
                showGlassChrome: false,
                pressedColor: GlassPalette.accentCyan.opacity(0.24),
                accessibilityLabel: "Влево",
                action: { onKey(.left, false) }
            ) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 19, weight: .bold))
                    .foregroundStyle(.white.opacity(0.92))
                    .frame(width: 56, height: 86)
            }
            .offset(x: -80)

            // Right
            RepeatableGlassControl(
                shape: Capsule(),
                showGlassChrome: false,
                pressedColor: GlassPalette.accentCyan.opacity(0.24),
                accessibilityLabel: "Вправо",
                action: { onKey(.right, false) }
            ) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 19, weight: .bold))
                    .foregroundStyle(.white.opacity(0.92))
                    .frame(width: 56, height: 86)
            }
            .offset(x: 80)

            // Center OK crystal disc
            Button {
                onKey(.enter, true)
            } label: {
                ZStack {
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [
                                    GlassPalette.accentCyan.opacity(0.24),
                                    Color.white.opacity(0.06)
                                ],
                                center: .topLeading,
                                startRadius: 6,
                                endRadius: 54
                            )
                        )
                    Text("OK")
                        .font(.system(size: 16, weight: .bold, design: .rounded))
                        .tracking(1.0)
                        .foregroundStyle(.white)
                }
                .frame(width: 86, height: 86)
            }
            .buttonStyle(
                LiquidGlassButtonStyle(
                    shape: Circle(),
                    tint: Color.white.opacity(0.11),
                    pressedTint: GlassPalette.accentCyan.opacity(0.36),
                    strokeOpacity: 1.0
                )
            )
            .accessibilityLabel("OK / Выбрать")
        }
        .frame(width: 228, height: 228)
    }
}

// MARK: - Touch Trackpad with Single-Finger Swipes & Two-Finger Back

private struct TouchTrackpadView: View {
    let onKey: (RemoteKey, Bool) -> Void

    @State private var feedbackSymbol: String?
    @State private var feedbackTask: Task<Void, Never>?
    @State private var touchPoint: CGPoint?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 34, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay {
                    RoundedRectangle(cornerRadius: 34, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(0.08),
                                    Color.white.opacity(0.025),
                                    GlassPalette.accentCyan.opacity(0.05)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                }
                .overlay {
                    TrackpadDotGrid()
                        .opacity(0.22)
                        .clipShape(RoundedRectangle(cornerRadius: 34, style: .continuous))
                }
                .overlay {
                    if let touchPoint {
                        Circle()
                            .fill(GlassPalette.accentCyan.opacity(0.30))
                            .frame(width: 78, height: 78)
                            .blur(radius: 20)
                            .position(touchPoint)
                            .allowsHitTesting(false)
                    }
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 34, style: .continuous)
                        .strokeBorder(GlassPalette.specularStroke, lineWidth: 1.15)
                }
                .shadow(color: .black.opacity(0.48), radius: 20, x: 0, y: 10)

            // Direction / tap transient indicator
            if let feedbackSymbol {
                Image(systemName: feedbackSymbol)
                    .font(.system(size: 32, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .shadow(color: GlassPalette.accentCyan.opacity(0.45), radius: 10)
                    .transition(.scale(scale: 0.7).combined(with: .opacity))
                    .allowsHitTesting(false)
            }

            // Bottom subtle hint
            VStack {
                Spacer()
                HStack(spacing: 10) {
                    Label("Свайп — курсор", systemImage: "arrow.up.and.down.and.arrow.left.and.right")
                    Text("•")
                    Text("Тап — OK")
                    Text("•")
                    Text("2 пальца — Назад")
                }
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.white.opacity(0.42))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .padding(.horizontal, 14)
                .padding(.bottom, 12)
            }
            .allowsHitTesting(false)

            TrackpadGestureOverlay(
                onDirection: { key, symbol in
                    onKey(key, false)
                    flash(symbol: symbol)
                },
                onTap: {
                    onKey(.enter, true)
                    flash(symbol: "checkmark.circle")
                },
                onTwoFingerBack: {
                    onKey(.back, true)
                    flash(symbol: "arrow.uturn.backward")
                },
                onTouchMove: { point in
                    touchPoint = point
                }
            )
            .clipShape(RoundedRectangle(cornerRadius: 34, style: .continuous))
        }
        .frame(maxWidth: .infinity)
        .frame(height: 228)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Сенсорный трекпад управления телевизором")
    }

    private func flash(symbol: String) {
        feedbackTask?.cancel()
        withAnimation(.easeOut(duration: 0.12)) {
            feedbackSymbol = symbol
        }
        feedbackTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(320))
            guard !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: 0.18)) {
                feedbackSymbol = nil
            }
        }
    }
}

private struct TrackpadDotGrid: View {
    var body: some View {
        Canvas { context, size in
            let spacing: CGFloat = 22
            let dotRadius: CGFloat = 1.15
            var y: CGFloat = spacing
            while y < size.height - spacing / 2 {
                var x: CGFloat = spacing
                while x < size.width - spacing / 2 {
                    let rect = CGRect(
                        x: x - dotRadius,
                        y: y - dotRadius,
                        width: dotRadius * 2,
                        height: dotRadius * 2
                    )
                    context.fill(Path(ellipseIn: rect), with: .color(.white.opacity(0.45)))
                    x += spacing
                }
                y += spacing
            }
        }
    }
}

/// UIKit-backed recognizer ensuring crisp continuous single-finger steps, tap-to-OK, and native two-finger back gestures.
private struct TrackpadGestureOverlay: UIViewRepresentable {
    let onDirection: (RemoteKey, String) -> Void
    let onTap: () -> Void
    let onTwoFingerBack: () -> Void
    let onTouchMove: (CGPoint?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onDirection: onDirection,
            onTap: onTap,
            onTwoFingerBack: onTwoFingerBack,
            onTouchMove: onTouchMove
        )
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isMultipleTouchEnabled = true

        let singleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleSingleTap))
        singleTap.numberOfTouchesRequired = 1

        let twoFingerTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTwoFingerBack))
        twoFingerTap.numberOfTouchesRequired = 2

        let twoFingerSwipeLeft = UISwipeGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTwoFingerBack))
        twoFingerSwipeLeft.numberOfTouchesRequired = 2
        twoFingerSwipeLeft.direction = .left

        let twoFingerSwipeDown = UISwipeGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTwoFingerBack))
        twoFingerSwipeDown.numberOfTouchesRequired = 2
        twoFingerSwipeDown.direction = .down

        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePan(_:)))
        pan.minimumNumberOfTouches = 1
        pan.maximumNumberOfTouches = 1

        singleTap.require(toFail: pan)
        singleTap.require(toFail: twoFingerTap)
        pan.require(toFail: twoFingerSwipeLeft)
        pan.require(toFail: twoFingerSwipeDown)

        view.addGestureRecognizer(singleTap)
        view.addGestureRecognizer(twoFingerTap)
        view.addGestureRecognizer(twoFingerSwipeLeft)
        view.addGestureRecognizer(twoFingerSwipeDown)
        view.addGestureRecognizer(pan)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onDirection = onDirection
        context.coordinator.onTap = onTap
        context.coordinator.onTwoFingerBack = onTwoFingerBack
        context.coordinator.onTouchMove = onTouchMove
    }

    @MainActor
    final class Coordinator: NSObject {
        var onDirection: (RemoteKey, String) -> Void
        var onTap: () -> Void
        var onTwoFingerBack: () -> Void
        var onTouchMove: (CGPoint?) -> Void

        private var lastStepPoint: CGPoint = .zero
        private let stepThreshold: CGFloat = 34

        init(
            onDirection: @escaping (RemoteKey, String) -> Void,
            onTap: @escaping () -> Void,
            onTwoFingerBack: @escaping () -> Void,
            onTouchMove: @escaping (CGPoint?) -> Void
        ) {
            self.onDirection = onDirection
            self.onTap = onTap
            self.onTwoFingerBack = onTwoFingerBack
            self.onTouchMove = onTouchMove
        }

        @objc func handleSingleTap() {
            onTap()
        }

        @objc func handleTwoFingerBack() {
            onTwoFingerBack()
        }

        @objc func handlePan(_ recognizer: UIPanGestureRecognizer) {
            guard let view = recognizer.view else { return }
            let location = recognizer.location(in: view)

            switch recognizer.state {
            case .began:
                lastStepPoint = location
                onTouchMove(location)
            case .changed:
                onTouchMove(location)
                let dx = location.x - lastStepPoint.x
                let dy = location.y - lastStepPoint.y

                if abs(dx) >= stepThreshold || abs(dy) >= stepThreshold {
                    if abs(dx) > abs(dy) {
                        if dx > 0 {
                            onDirection(.right, "chevron.right")
                        } else {
                            onDirection(.left, "chevron.left")
                        }
                    } else {
                        if dy > 0 {
                            onDirection(.down, "chevron.down")
                        } else {
                            onDirection(.up, "chevron.up")
                        }
                    }
                    lastStepPoint = location
                }
            default:
                onTouchMove(nil)
            }
        }
    }
}
