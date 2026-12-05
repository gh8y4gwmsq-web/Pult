import SwiftUI

struct RemoteRootView: View {
    @Bindable var viewModel: RemoteViewModel
    @State private var pulseOnlineDot: Bool = false

    var body: some View {
        ZStack {
            AmbientBackdropView(status: viewModel.connectionStatus)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 14) {
                    topBar

                    if let banner = viewModel.activeBanner {
                        bannerView(banner)
                            .transition(.move(edge: .top).combined(with: .opacity))
                    } else if viewModel.connectionStatus == .awaitingApproval {
                        approvalHintBanner
                            .transition(.opacity)
                    } else if viewModel.activeDevice == nil {
                        emptySetupPrompt
                    }

                    ControlPadView(mode: $viewModel.inputMode) { key, strong in
                        viewModel.sendKey(key, strongHaptic: strong)
                    }
                    .padding(.top, 2)

                    systemActionsRow

                    rockersAndThumbCluster

                    mediaTransportRow

                    quickAppsStrip
                }
                .padding(.horizontal, 18)
                .padding(.top, 10)
                .padding(.bottom, 22)
                .frame(maxWidth: 460)
                .frame(maxWidth: .infinity)
            }
        }
        .sheet(isPresented: $viewModel.showKeyboardSheet) {
            KeyboardSheetView(viewModel: viewModel)
        }
        .sheet(isPresented: $viewModel.showDeviceSheet) {
            DeviceManagerSheetView(viewModel: viewModel)
        }
        .sensoryFeedback(.impact(flexibility: .soft, intensity: 0.72), trigger: viewModel.softHapticTrigger)
        .sensoryFeedback(.impact(weight: .medium), trigger: viewModel.mediumHapticTrigger)
        .sensoryFeedback(.success, trigger: viewModel.successHapticTrigger)
        .sensoryFeedback(.warning, trigger: viewModel.errorHapticTrigger)
        .onAppear {
            withAnimation(.easeInOut(duration: 1.8).repeatForever(autoreverses: true)) {
                pulseOnlineDot = true
            }
        }
    }

    // MARK: - Top Bar (TV Selector + Smart Power / WoL)

    private var topBar: some View {
        HStack(spacing: 12) {
            Button {
                viewModel.showDeviceSheet = true
            } label: {
                HStack(spacing: 10) {
                    ZStack {
                        if viewModel.connectionStatus.isOnline || viewModel.connectionStatus.isBusy {
                            Circle()
                                .fill(statusDotColor.opacity(0.35))
                                .frame(width: 16, height: 16)
                                .scaleEffect(pulseOnlineDot ? 1.25 : 0.75)
                        }
                        Circle()
                            .fill(statusDotColor)
                            .frame(width: 8, height: 8)
                    }
                    .frame(width: 18, height: 18)

                    VStack(alignment: .leading, spacing: 1) {
                        Text(viewModel.activeDevice?.name ?? "Добавить Samsung TV")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)

                        Text(statusSubtitle)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.white.opacity(0.6))
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white.opacity(0.55))
                }
                .padding(.horizontal, 14)
                .frame(height: 52)
            }
            .buttonStyle(LiquidGlassButtonStyle(shape: Capsule()))
            .accessibilityLabel("Выбор телевизора")

            Button {
                viewModel.handlePowerButtonTap()
            } label: {
                ZStack {
                    if viewModel.connectionStatus == .wakingUp {
                        ProgressView()
                            .controlSize(.small)
                            .tint(GlassPalette.warningAmber)
                    } else {
                        Image(systemName: "power")
                            .font(.system(size: 20, weight: .bold))
                            .foregroundStyle(powerIconColor)
                    }
                }
                .frame(width: 52, height: 52)
            }
            .buttonStyle(
                LiquidGlassButtonStyle(
                    shape: Circle(),
                    tint: powerButtonTint,
                    pressedTint: powerIconColor.opacity(0.35)
                )
            )
            .contextMenu {
                Button {
                    viewModel.sendWakeOnLAN()
                } label: {
                    Label("Включить через Wake-on-LAN", systemImage: "bolt.fill")
                }

                Button {
                    viewModel.sendPowerKeyDirectly()
                } label: {
                    Label("Отправить KEY_POWER", systemImage: "power")
                }

                Button {
                    viewModel.reconnectActiveDevice()
                } label: {
                    Label("Переподключить WebSocket", systemImage: "arrow.clockwise")
                }
            }
            .accessibilityLabel(viewModel.connectionStatus.isOnline ? "Выключить ТВ" : "Включить ТВ через Wake-on-LAN")
        }
    }

    private var statusDotColor: Color {
        switch viewModel.connectionStatus {
        case .connected:
            return GlassPalette.onlineGreen
        case .connecting, .awaitingApproval, .reconnecting, .wakingUp:
            return GlassPalette.warningAmber
        case .unauthorized:
            return GlassPalette.dangerRose
        case .disconnected:
            return Color.white.opacity(0.35)
        }
    }

    private var statusSubtitle: String {
        guard let device = viewModel.activeDevice else {
            return "UE55DU8000UXCE • Нажмите для поиска"
        }
        if viewModel.connectionStatus == .connected {
            return "\(device.modelName) • Онлайн"
        }
        return "\(viewModel.connectionStatus.title) • \(device.ipAddress)"
    }

    private var powerIconColor: Color {
        viewModel.connectionStatus.isOnline ? GlassPalette.dangerRose : GlassPalette.onlineGreen
    }

    private var powerButtonTint: Color {
        viewModel.connectionStatus.isOnline
            ? GlassPalette.dangerRose.opacity(0.18)
            : GlassPalette.onlineGreen.opacity(0.16)
    }

    // MARK: - Banners

    private func bannerView(_ banner: StatusBanner) -> some View {
        let accent: Color = switch banner.tone {
        case .info: GlassPalette.accentCyan
        case .success: GlassPalette.onlineGreen
        case .warning: GlassPalette.warningAmber
        case .error: GlassPalette.dangerRose
        }

        let icon: String = switch banner.tone {
        case .info: "info.circle.fill"
        case .success: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .error: "xmark.octagon.fill"
        }

        return HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.caption.weight(.bold))
                .foregroundStyle(accent)
            Text(banner.message)
                .font(.caption.weight(.medium))
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 9)
        .liquidGlass(
            in: RoundedRectangle(cornerRadius: 16, style: .continuous),
            tint: accent.opacity(0.14),
            shadowRadius: 8
        )
    }

    private var approvalHintBanner: some View {
        HStack(spacing: 10) {
            ProgressView()
                .controlSize(.mini)
                .tint(GlassPalette.warningAmber)
            Text("Нажмите «Разрешить» на экране Samsung TV для сохранения токена.")
                .font(.caption.weight(.medium))
                .foregroundStyle(.white.opacity(0.92))
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 9)
        .liquidGlass(
            in: RoundedRectangle(cornerRadius: 16, style: .continuous),
            tint: GlassPalette.warningAmber.opacity(0.16),
            shadowRadius: 8
        )
    }

    private var emptySetupPrompt: some View {
        Button {
            viewModel.showDeviceSheet = true
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "dot.radiowaves.left.and.right")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(GlassPalette.accentCyan)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Подключите Samsung DU8000")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                    Text("Автопоиск по Wi-Fi или ввод IP-адреса")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.6))
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white.opacity(0.5))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .buttonStyle(
            LiquidGlassButtonStyle(
                shape: RoundedRectangle(cornerRadius: 18, style: .continuous),
                tint: GlassPalette.accentCyan.opacity(0.14)
            )
        )
    }

    // MARK: - System Actions Row

    private var systemActionsRow: some View {
        HStack(spacing: 10) {
            actionTile(title: "Назад", symbol: "arrow.uturn.backward", key: .back)
            actionTile(title: "Домой", symbol: "house.fill", key: .home, accent: true)
            actionTile(title: "Источник", symbol: "rectangle.portrait.and.arrow.right", key: .source)
            actionTile(title: "Меню", symbol: "gearshape.fill", key: .menu)
        }
    }

    private func actionTile(title: String, symbol: String, key: RemoteKey, accent: Bool = false) -> some View {
        Button {
            viewModel.sendKey(key, strongHaptic: accent)
        } label: {
            VStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(accent ? .white : .white.opacity(0.88))
                Text(title)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.white.opacity(0.62))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 54)
        }
        .buttonStyle(
            LiquidGlassButtonStyle(
                shape: RoundedRectangle(cornerRadius: 18, style: .continuous),
                tint: accent ? Color.white.opacity(0.10) : GlassPalette.surfaceTint
            )
        )
        .accessibilityLabel(title)
    }

    // MARK: - Dual Rockers (Volume / Channels) + Thumb-Zone Keyboard

    private var rockersAndThumbCluster: some View {
        HStack(spacing: 14) {
            verticalRocker(
                title: "VOL",
                topSymbol: "plus",
                bottomSymbol: "minus",
                topLabel: "Громкость плюс",
                bottomLabel: "Громкость минус",
                topAction: { viewModel.sendKey(.volumeUp) },
                bottomAction: { viewModel.sendKey(.volumeDown) }
            )

            VStack(spacing: 11) {
                Button {
                    viewModel.sendKey(.mute, strongHaptic: true)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "speaker.slash.fill")
                            .font(.system(size: 15, weight: .semibold))
                        Text("Звук")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(.white.opacity(0.9))
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
                }
                .buttonStyle(LiquidGlassButtonStyle(shape: Capsule()))
                .accessibilityLabel("Выключить звук (Mute)")

                // Always-in-thumb-reach Keyboard launcher
                Button {
                    viewModel.mediumHapticTrigger &+= 1
                    viewModel.showKeyboardSheet = true
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: "keyboard.fill")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(.white)
                        Text("Клавиатура")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white.opacity(0.9))
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 62)
                }
                .buttonStyle(
                    LiquidGlassButtonStyle(
                        shape: RoundedRectangle(cornerRadius: 22, style: .continuous),
                        tint: GlassPalette.accentCyan.opacity(0.24),
                        pressedTint: GlassPalette.accentCyan.opacity(0.42)
                    )
                )
                .accessibilityLabel("Открыть клавиатуру для телевизора")

                Button {
                    viewModel.sendKey(.info)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "info.circle")
                            .font(.system(size: 14, weight: .semibold))
                        Text("Инфо")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(.white.opacity(0.86))
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
                }
                .buttonStyle(LiquidGlassButtonStyle(shape: Capsule()))
                .accessibilityLabel("Информация о контенте")
            }
            .frame(maxWidth: .infinity)

            verticalRocker(
                title: "CH",
                topSymbol: "chevron.up",
                bottomSymbol: "chevron.down",
                topLabel: "Следующий канал",
                bottomLabel: "Предыдущий канал",
                topAction: { viewModel.sendKey(.channelUp) },
                bottomAction: { viewModel.sendKey(.channelDown) }
            )
        }
    }

    private func verticalRocker(
        title: String,
        topSymbol: String,
        bottomSymbol: String,
        topLabel: String,
        bottomLabel: String,
        topAction: @escaping () -> Void,
        bottomAction: @escaping () -> Void
    ) -> some View {
        VStack(spacing: 0) {
            RepeatableGlassControl(
                shape: UnevenRoundedRectangle(
                    topLeadingRadius: 28,
                    bottomLeadingRadius: 6,
                    bottomTrailingRadius: 6,
                    topTrailingRadius: 28
                ),
                showGlassChrome: false,
                accessibilityLabel: topLabel,
                action: topAction
            ) {
                Image(systemName: topSymbol)
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(.white.opacity(0.92))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            Text(title)
                .font(.system(size: 10, weight: .bold, design: .rounded))
                .tracking(1.1)
                .foregroundStyle(.white.opacity(0.42))
                .frame(height: 22)

            RepeatableGlassControl(
                shape: UnevenRoundedRectangle(
                    topLeadingRadius: 6,
                    bottomLeadingRadius: 28,
                    bottomTrailingRadius: 28,
                    topTrailingRadius: 6
                ),
                showGlassChrome: false,
                accessibilityLabel: bottomLabel,
                action: bottomAction
            ) {
                Image(systemName: bottomSymbol)
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(.white.opacity(0.92))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: 78, height: 172)
        .liquidGlass(in: RoundedRectangle(cornerRadius: 28, style: .continuous))
    }

    // MARK: - Media Transport Bar

    private var mediaTransportRow: some View {
        HStack(spacing: 0) {
            transportButton("backward.fill", label: "Перемотка назад", key: .rewind)
            dividerHairline
            transportButton("play.fill", label: "Воспроизвести", key: .play)
            dividerHairline
            transportButton("pause.fill", label: "Пауза", key: .pause)
            dividerHairline
            transportButton("forward.fill", label: "Перемотка вперёд", key: .fastForward)
        }
        .frame(height: 48)
        .liquidGlass(in: Capsule(), tint: Color.white.opacity(0.05), shadowRadius: 10)
    }

    private func transportButton(_ symbol: String, label: String, key: RemoteKey) -> some View {
        Button {
            viewModel.sendKey(key)
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white.opacity(0.9))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private var dividerHairline: some View {
        Rectangle()
            .fill(Color.white.opacity(0.08))
            .frame(width: 0.7, height: 22)
    }

    // MARK: - Quick Launch Tizen Apps

    private var quickAppsStrip: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("ПРИЛОЖЕНИЯ")
                .font(.system(size: 10, weight: .bold, design: .rounded))
                .tracking(1.0)
                .foregroundStyle(.white.opacity(0.42))
                .padding(.leading, 6)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(TizenApp.defaults) { app in
                        Button {
                            viewModel.launchApp(app)
                        } label: {
                            HStack(spacing: 8) {
                                ZStack {
                                    Circle()
                                        .fill(app.accentColor.opacity(0.24))
                                        .frame(width: 28, height: 28)
                                    Image(systemName: app.systemImage)
                                        .font(.system(size: 12, weight: .bold))
                                        .foregroundStyle(app.accentColor)
                                }

                                Text(app.name)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white.opacity(0.92))
                                    .lineLimit(1)
                            }
                            .padding(.leading, 8)
                            .padding(.trailing, 13)
                            .frame(height: 44)
                        }
                        .buttonStyle(
                            LiquidGlassButtonStyle(
                                shape: Capsule(),
                                tint: app.accentColor.opacity(0.09),
                                pressedTint: app.accentColor.opacity(0.24)
                            )
                        )
                        .accessibilityLabel("Запустить \(app.name)")
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }
}
