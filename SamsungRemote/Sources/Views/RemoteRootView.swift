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
                .padding(.bottom, 24)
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
        .sheet(isPresented: $viewModel.showAllAppsSheet) {
            AllAppsSheetView(viewModel: viewModel)
        }
        .sheet(isPresented: $viewModel.showAndroidTVPinPrompt) {
            AndroidTVPairingSheetView(viewModel: viewModel)
        }
        .alert("PIN-код Sony Bravia", isPresented: $viewModel.showSonyPinPrompt) {
            TextField("4-значный PIN с экрана ТВ", text: $viewModel.sonyPinInput)
                .keyboardType(.numberPad)
            Button("Подключить") {
                viewModel.submitSonyPairingPIN(viewModel.sonyPinInput)
            }
            Button("Отмена", role: .cancel) {
                viewModel.sonyPinInput = ""
            }
        } message: {
            Text("Введите PIN-код, который отобразился на экране телевизора Sony.")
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
                HStack(spacing: 11) {
                    ZStack {
                        if viewModel.connectionStatus.isOnline || viewModel.connectionStatus.isBusy {
                            Circle()
                                .fill(statusDotColor.opacity(0.35))
                                .frame(width: 18, height: 18)
                                .scaleEffect(pulseOnlineDot ? 1.25 : 0.72)
                        }
                        Circle()
                            .fill(statusDotColor)
                            .frame(width: 8, height: 8)
                            .shadow(color: statusDotColor.opacity(0.7), radius: 4)
                    }
                    .frame(width: 20, height: 20)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(viewModel.activeDevice?.name ?? "Выбрать телевизор")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)

                        Text(statusSubtitle)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.white.opacity(0.62))
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white.opacity(0.55))
                }
                .padding(.horizontal, 14)
                .frame(height: 54)
            }
            .buttonStyle(LiquidGlassButtonStyle(shape: Capsule()))
            .accessibilityLabel("Выбор телевизора")

            Button {
                viewModel.handlePowerButtonTap()
            } label: {
                ZStack {
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [powerIconColor.opacity(0.28), Color.clear],
                                center: .center,
                                startRadius: 4,
                                endRadius: 26
                            )
                        )

                    if viewModel.connectionStatus == .wakingUp {
                        ProgressView()
                            .controlSize(.small)
                            .tint(GlassPalette.warningAmber)
                    } else {
                        Image(systemName: "power")
                            .font(.system(size: 20, weight: .bold))
                            .foregroundStyle(powerIconColor)
                            .shadow(color: powerIconColor.opacity(0.55), radius: 6)
                    }
                }
                .frame(width: 54, height: 54)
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
            return "Smart TV • Нажмите для поиска"
        }
        if viewModel.connectionStatus == .connected {
            return "\(device.brand.shortBadge) • \(device.modelName) • Онлайн"
        }
        return "\(device.brand.shortBadge) • \(viewModel.connectionStatus.title) • \(device.ipAddress)"
    }

    private var powerIconColor: Color {
        viewModel.connectionStatus.isOnline ? GlassPalette.dangerRose : GlassPalette.onlineGreen
    }

    private var powerButtonTint: Color {
        viewModel.connectionStatus.isOnline
            ? GlassPalette.dangerRose.opacity(0.16)
            : GlassPalette.onlineGreen.opacity(0.15)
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
                .foregroundStyle(.white.opacity(0.94))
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
            Text(
                viewModel.activeDevice?.brand == .yasin || viewModel.activeDevice?.brand == .dial
                    ? "Введите 6-значный код с экрана телевизора для сопряжения."
                    : "Нажмите «Разрешить» на экране телевизора для сохранения ключа."
            )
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
                if viewModel.isScanning {
                    ProgressView()
                        .controlSize(.small)
                        .tint(GlassPalette.accentCyan)
                } else {
                    Image(systemName: "dot.radiowaves.left.and.right")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(GlassPalette.accentCyan)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(viewModel.isScanning ? "Автопоиск телевизоров в Wi-Fi…" : "Подключите телевизор по Wi-Fi")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                    Text("Samsung, LG, Yasin, Roku, Sony, Philips и DIAL")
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
                    .foregroundStyle(accent ? GlassPalette.accentCyan : .white.opacity(0.9))
                Text(title)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.white.opacity(0.64))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 54)
        }
        .buttonStyle(
            LiquidGlassButtonStyle(
                shape: RoundedRectangle(cornerRadius: 18, style: .continuous),
                tint: accent ? GlassPalette.accentCyan.opacity(0.11) : GlassPalette.surfaceTint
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
                            .font(.system(size: 14, weight: .semibold))
                        Text("Без звука")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(.white.opacity(0.92))
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
                }
                .buttonStyle(LiquidGlassButtonStyle(shape: Capsule()))
                .accessibilityLabel("Выключить звук (Mute)")

                // Always-in-thumb-reach luminous Keyboard launcher
                Button {
                    viewModel.mediumHapticTrigger &+= 1
                    viewModel.showKeyboardSheet = true
                } label: {
                    ZStack {
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .fill(
                                RadialGradient(
                                    colors: [
                                        GlassPalette.accentCyan.opacity(0.24),
                                        GlassPalette.accentIndigo.opacity(0.10),
                                        Color.clear
                                    ],
                                    center: .topLeading,
                                    startRadius: 4,
                                    endRadius: 96
                                )
                            )

                        VStack(spacing: 4) {
                            Image(systemName: "keyboard.fill")
                                .font(.system(size: 20, weight: .semibold))
                                .foregroundStyle(.white)
                            Text("Клавиатура")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.white.opacity(0.92))
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 62)
                }
                .buttonStyle(
                    LiquidGlassButtonStyle(
                        shape: RoundedRectangle(cornerRadius: 22, style: .continuous),
                        tint: GlassPalette.accentCyan.opacity(0.20),
                        pressedTint: GlassPalette.accentCyan.opacity(0.40)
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
                    .foregroundStyle(.white.opacity(0.88))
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
                pressedColor: GlassPalette.accentCyan.opacity(0.20),
                accessibilityLabel: topLabel,
                action: topAction
            ) {
                Image(systemName: topSymbol)
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(.white.opacity(0.94))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            HStack(spacing: 6) {
                Rectangle()
                    .fill(Color.white.opacity(0.10))
                    .frame(height: 0.6)
                Text(title)
                    .font(.system(size: 9, weight: .bold, design: .rounded))
                    .tracking(1.1)
                    .foregroundStyle(.white.opacity(0.45))
                Rectangle()
                    .fill(Color.white.opacity(0.10))
                    .frame(height: 0.6)
            }
            .padding(.horizontal, 10)
            .frame(height: 22)

            RepeatableGlassControl(
                shape: UnevenRoundedRectangle(
                    topLeadingRadius: 6,
                    bottomLeadingRadius: 28,
                    bottomTrailingRadius: 28,
                    topTrailingRadius: 6
                ),
                showGlassChrome: false,
                pressedColor: GlassPalette.accentCyan.opacity(0.20),
                accessibilityLabel: bottomLabel,
                action: bottomAction
            ) {
                Image(systemName: bottomSymbol)
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(.white.opacity(0.94))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: 80, height: 172)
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
                .foregroundStyle(.white.opacity(0.92))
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

    // MARK: - Quick Launch Tizen Apps + All Installed Apps

    private var quickAppsStrip: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("ПРИЛОЖЕНИЯ")
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .tracking(1.0)
                    .foregroundStyle(.white.opacity(0.45))
                    .padding(.leading, 6)

                Spacer()

                Button {
                    viewModel.softHapticTrigger &+= 1
                    viewModel.showAllAppsSheet = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "square.grid.2x2")
                            .font(.system(size: 10, weight: .semibold))
                        Text(viewModel.installedTVApps.isEmpty ? "Все" : "Все (\(viewModel.installedTVApps.count))")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(GlassPalette.accentCyan)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                }
                .buttonStyle(
                    LiquidGlassButtonStyle(
                        shape: Capsule(),
                        tint: GlassPalette.accentCyan.opacity(0.10)
                    )
                )
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(TizenApp.defaults) { app in
                        let isLaunching = viewModel.launchingAppID == app.id
                        Button {
                            viewModel.launchApp(app)
                        } label: {
                            HStack(spacing: 9) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .fill(
                                            LinearGradient(
                                                colors: [
                                                    app.accentColor.opacity(0.42),
                                                    app.accentColor.opacity(0.18)
                                                ],
                                                startPoint: .topLeading,
                                                endPoint: .bottomTrailing
                                            )
                                        )
                                        .frame(width: 30, height: 30)
                                        .overlay {
                                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                .strokeBorder(app.accentColor.opacity(0.45), lineWidth: 0.7)
                                        }

                                    if isLaunching {
                                        ProgressView()
                                            .controlSize(.mini)
                                            .tint(.white)
                                    } else {
                                        Image(systemName: app.systemImage)
                                            .font(.system(size: 13, weight: .bold))
                                            .foregroundStyle(.white)
                                    }
                                }

                                Text(app.name)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white.opacity(0.94))
                                    .lineLimit(1)
                            }
                            .padding(.leading, 8)
                            .padding(.trailing, 14)
                            .frame(height: 46)
                        }
                        .buttonStyle(
                            LiquidGlassButtonStyle(
                                shape: RoundedRectangle(cornerRadius: 16, style: .continuous),
                                tint: app.accentColor.opacity(0.11),
                                pressedTint: app.accentColor.opacity(0.28)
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

private struct AndroidTVPairingSheetView: View {
    @Bindable var viewModel: RemoteViewModel
    @FocusState private var isFocused: Bool

    private var sanitizedCode: String {
        String(
            viewModel.androidTVPinInput
                .uppercased()
                .filter { $0.isHexDigit }
                .prefix(6)
        )
    }

    var body: some View {
        NavigationStack {
            ZStack {
                AmbientBackdropView(status: viewModel.connectionStatus)

                VStack(spacing: 18) {
                    ZStack {
                        Circle()
                            .fill(GlassPalette.accentCyan.opacity(0.18))
                            .frame(width: 62, height: 62)
                        Image(systemName: "lock.shield.fill")
                            .font(.system(size: 26, weight: .semibold))
                            .foregroundStyle(GlassPalette.accentCyan)
                    }
                    .padding(.top, 8)

                    VStack(spacing: 6) {
                        Text("Код с экрана телевизора")
                            .font(.title3.weight(.bold))
                            .foregroundStyle(.white)
                        Text("На экране «\(viewModel.activeDevice?.name ?? "ТВ")» появился 6-значный код из цифр и букв (A–F). Введите его для сопряжения:")
                            .font(.footnote)
                            .foregroundStyle(.white.opacity(0.68))
                            .multilineTextAlignment(.center)
                    }

                    TextField("Например: A1B2C3", text: $viewModel.androidTVPinInput)
                        .focused($isFocused)
                        .keyboardType(.asciiCapable)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled(true)
                        .multilineTextAlignment(.center)
                        .font(.system(size: 26, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                        .padding(.vertical, 14)
                        .padding(.horizontal, 16)
                        .liquidGlass(in: RoundedRectangle(cornerRadius: 18, style: .continuous), tint: Color.white.opacity(0.08))
                        .onChange(of: viewModel.androidTVPinInput) { _, newValue in
                            let filtered = String(newValue.uppercased().filter { $0.isHexDigit }.prefix(6))
                            if filtered != newValue {
                                viewModel.androidTVPinInput = filtered
                            }
                            if viewModel.androidTVPairingError != nil {
                                viewModel.androidTVPairingError = nil
                            }
                        }

                    if let error = viewModel.androidTVPairingError {
                        Text(error)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(GlassPalette.dangerRose)
                            .multilineTextAlignment(.center)
                    }

                    Button {
                        viewModel.submitAndroidTVPairingCode(sanitizedCode)
                    } label: {
                        HStack(spacing: 8) {
                            if viewModel.isSubmittingAndroidTVCode {
                                ProgressView()
                                    .controlSize(.small)
                                    .tint(.white)
                            } else {
                                Image(systemName: "checkmark.circle.fill")
                            }
                            Text("Подтвердить код")
                                .font(.headline)
                        }
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 50)
                    }
                    .buttonStyle(
                        LiquidGlassButtonStyle(
                            shape: RoundedRectangle(cornerRadius: 16, style: .continuous),
                            tint: GlassPalette.accentCyan.opacity(0.32)
                        )
                    )
                    .disabled(sanitizedCode.count != 6 || viewModel.isSubmittingAndroidTVCode)

                    Spacer()
                }
                .padding(.horizontal, 22)
                .padding(.top, 10)
            }
            .navigationTitle("Сопряжение с ТВ")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Отмена") {
                        viewModel.cancelAndroidTVPairing()
                    }
                }
            }
            .onAppear {
                isFocused = true
            }
        }
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
        .presentationCornerRadius(32)
        .interactiveDismissDisabled(viewModel.isSubmittingAndroidTVCode)
    }
}

