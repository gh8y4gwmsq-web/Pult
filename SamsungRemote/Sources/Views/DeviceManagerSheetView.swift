import SwiftUI

struct DeviceManagerSheetView: View {
    @Bindable var viewModel: RemoteViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var manualIP: String = ""
    @State private var selectedBrand: TVBrand? = nil
    @State private var manualName: String = ""
    @State private var manualMAC: String = ""
    @State private var manualSonyPSK: String = ""
    @State private var showAdvancedManual: Bool = false

    @State private var editingMACDevice: TVDevice?
    @State private var macEditText: String = ""

    var body: some View {
        NavigationStack {
            ZStack {
                AmbientBackdropView(status: viewModel.connectionStatus)

                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 18) {
                        savedDevicesSection
                        discoverySection
                        manualIPSection
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 12)
                }
            }
            .navigationTitle("Телевизоры")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Закрыть") {
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .alert(
                "MAC-адрес для Wake-on-LAN",
                isPresented: Binding(
                    get: { editingMACDevice != nil },
                    set: { if !$0 { editingMACDevice = nil } }
                )
            ) {
                TextField("AA:BB:CC:DD:EE:FF", text: $macEditText)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled(true)
                Button("Сохранить") {
                    if let device = editingMACDevice {
                        _ = viewModel.updateMACAddress(macEditText, for: device)
                    }
                    editingMACDevice = nil
                }
                Button("Отмена", role: .cancel) {
                    editingMACDevice = nil
                }
            } message: {
                Text("Укажите Wi-Fi или Ethernet MAC-адрес телевизора из настроек сети ТВ.")
            }
            .onAppear {
                if !viewModel.isScanning {
                    viewModel.startDiscovery(silent: true, autoAddFound: true)
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .presentationCornerRadius(32)
    }

    // MARK: - Saved Devices

    private var savedDevicesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeader("Сохранённые ТВ", icon: "tv.fill")

            if viewModel.savedDevices.isEmpty {
                Text("Нет сохранённых телевизоров. Запустите поиск в Wi-Fi или добавьте IP-адрес вручную.")
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.55))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                    .liquidGlass(in: RoundedRectangle(cornerRadius: 20, style: .continuous), shadowRadius: 8)
            } else {
                VStack(spacing: 10) {
                    ForEach(viewModel.savedDevices) { device in
                        savedDeviceCard(device)
                    }
                }
            }
        }
    }

    private func savedDeviceCard(_ device: TVDevice) -> some View {
        let isActive = viewModel.activeDevice?.id == device.id
        let isOnline = isActive && viewModel.connectionStatus.isOnline
        let hasToken = viewModel.hasSavedToken(for: device)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(isOnline ? GlassPalette.onlineGreen.opacity(0.22) : Color.white.opacity(0.08))
                        .frame(width: 40, height: 40)
                    Image(systemName: device.brand.systemIcon)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(isOnline ? GlassPalette.onlineGreen : .white.opacity(0.85))
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(device.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)

                        Text(device.brand.shortBadge)
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(GlassPalette.accentCyan)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(GlassPalette.accentCyan.opacity(0.14)))

                        if isActive {
                            Text(isOnline ? "Активен" : "Выбран")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(isOnline ? GlassPalette.onlineGreen : .white.opacity(0.8))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(
                                    Capsule().fill(
                                        (isOnline ? GlassPalette.onlineGreen : Color.white).opacity(0.16)
                                    )
                                )
                        }
                    }

                    Text(device.displaySubtitle)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.6))
                        .lineLimit(1)

                    HStack(spacing: 8) {
                        Text("MAC: \(device.macAddress ?? "не указан")")
                        if device.brand == .samsung || device.brand == .lg || device.brand == .sony ||
                            device.brand == .yasin ||
                            (device.brand == .dial && (device.port == 6466 || device.osVersion?.localizedCaseInsensitiveContains("Remote") == true)) {
                            Text("•")
                            Text(hasToken ? "Ключ сохранён" : "Нужно сопряжение")
                                .foregroundStyle(hasToken ? GlassPalette.onlineGreen.opacity(0.85) : GlassPalette.warningAmber.opacity(0.9))
                        }
                    }
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.white.opacity(0.45))
                }

                Spacer(minLength: 0)

                Menu {
                    Button {
                        viewModel.connect(to: device)
                        dismiss()
                    } label: {
                        Label("Подключиться", systemImage: "bolt.horizontal.fill")
                    }

                    Button {
                        viewModel.requestPairing(for: device)
                        dismiss()
                    } label: {
                        Label("Запросить код на ТВ (Сопряжение)", systemImage: "lock.shield")
                    }

                    Button {
                        viewModel.sendWakeOnLAN(for: device)
                        dismiss()
                    } label: {
                        Label("Включить (Wake-on-LAN)", systemImage: "power")
                    }

                    Button {
                        Task { await viewModel.refreshMetadata(for: device) }
                    } label: {
                        Label("Обновить данные ТВ", systemImage: "arrow.clockwise")
                    }

                    Button {
                        macEditText = device.macAddress ?? ""
                        editingMACDevice = device
                    } label: {
                        Label("Указать MAC вручную", systemImage: "network")
                    }

                    if hasToken {
                        Button {
                            viewModel.resetPairingToken(for: device)
                        } label: {
                            Label("Сбросить ключ сопряжения", systemImage: "key.slash")
                        }
                    }

                    Divider()

                    Button(role: .destructive) {
                        viewModel.removeDevice(device)
                    } label: {
                        Label("Удалить ТВ", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.white.opacity(0.6))
                        .frame(width: 34, height: 34)
                }
            }
        }
        .padding(14)
        .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .onTapGesture {
            viewModel.connect(to: device)
            dismiss()
        }
        .liquidGlass(
            in: RoundedRectangle(cornerRadius: 22, style: .continuous),
            tint: isActive ? GlassPalette.accentCyan.opacity(0.11) : GlassPalette.surfaceTint,
            shadowRadius: 10
        )
    }

    // MARK: - Multi-Brand Discovery

    private var discoverySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                sectionHeader(
                    viewModel.discoveredDevices.isEmpty
                        ? "Все ТВ в сети Wi-Fi"
                        : "В сети Wi-Fi (\(viewModel.discoveredDevices.count))",
                    icon: "dot.radiowaves.left.and.right"
                )
                Spacer()
                Button {
                    viewModel.startDiscovery(silent: false, autoAddFound: true)
                } label: {
                    HStack(spacing: 6) {
                        if viewModel.isScanning {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(.white)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.caption.weight(.bold))
                        }
                        Text(viewModel.isScanning ? "Поиск…" : "Обновить")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                }
                .buttonStyle(
                    LiquidGlassButtonStyle(
                        shape: Capsule(),
                        tint: GlassPalette.accentCyan.opacity(0.24)
                    )
                )
                .disabled(viewModel.isScanning)
            }

            if viewModel.discoveredDevices.isEmpty {
                HStack(spacing: 10) {
                    Image(systemName: viewModel.isScanning ? "antenna.radiowaves.left.and.right" : "wifi")
                        .foregroundStyle(.white.opacity(0.5))
                    Text(
                        viewModel.isScanning
                            ? "Поиск Samsung, LG, Yasin, Roku, Sony, Philips и Google TV…"
                            : "Нажмите «Обновить». Поддерживаются Samsung, LG webOS, Yasin, Roku, Sony Bravia, Philips и DIAL."
                    )
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.58))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .liquidGlass(in: RoundedRectangle(cornerRadius: 20, style: .continuous), shadowRadius: 8)
            } else {
                VStack(spacing: 8) {
                    ForEach(viewModel.discoveredDevices) { found in
                        Button {
                            viewModel.saveAndSelectDevice(found)
                            dismiss()
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "plus.circle.fill")
                                    .font(.title3)
                                    .foregroundStyle(GlassPalette.accentCyan)

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(found.name)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.white)
                                        Text(found.brand.shortBadge)
                                            .font(.system(size: 10, weight: .bold))
                                            .foregroundStyle(GlassPalette.accentCyan)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Capsule().fill(GlassPalette.accentCyan.opacity(0.15)))
                                    }
                                    Text("\(found.modelName) • \(found.ipAddress)")
                                        .font(.caption)
                                        .foregroundStyle(.white.opacity(0.62))
                                    if let mac = found.macAddress {
                                        Text("MAC: \(mac)")
                                            .font(.caption2)
                                            .foregroundStyle(.white.opacity(0.45))
                                    }
                                }

                                Spacer()

                                Text("Выбрать")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(GlassPalette.accentCyan)
                            }
                            .padding(14)
                        }
                        .buttonStyle(LiquidGlassButtonStyle(shape: RoundedRectangle(cornerRadius: 20, style: .continuous)))
                    }
                }
            }
        }
    }

    // MARK: - Manual IP Entry

    private var manualIPSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeader("Добавить по IP-адресу", icon: "number.square")

            VStack(spacing: 12) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        brandChip(title: "Авто", brand: nil)
                        ForEach(TVBrand.allCases) { brand in
                            brandChip(title: brand.shortBadge, brand: brand)
                        }
                    }
                }

                TextField("IP телевизора (например, 192.168.1.50)", text: $manualIP)
                    .keyboardType(.decimalPad)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .background(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(Color.white.opacity(0.08))
                    )

                if selectedBrand == .sony {
                    TextField("Pre-Shared Key (PSK, если включён на Sony)", text: $manualSonyPSK)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(Color.white.opacity(0.07))
                        )
                }

                DisclosureGroup("Дополнительно (имя и MAC для WoL)", isExpanded: $showAdvancedManual) {
                    VStack(spacing: 10) {
                        TextField("Имя (по умолчанию с ТВ)", text: $manualName)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(Color.white.opacity(0.07))
                            )

                        TextField("MAC-адрес (AA:BB:CC:DD:EE:FF)", text: $manualMAC)
                            .textInputAutocapitalization(.characters)
                            .autocorrectionDisabled(true)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(Color.white.opacity(0.07))
                            )
                    }
                    .padding(.top, 8)
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(.white.opacity(0.72))
                .tint(.white.opacity(0.72))

                if let error = viewModel.manualEntryError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(GlassPalette.dangerRose)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                HStack(spacing: 10) {
                    Button {
                        Task {
                            let ok = await viewModel.addOrUpdateDeviceByIP(
                                ipAddress: manualIP,
                                preferredBrand: selectedBrand,
                                fallbackName: manualName,
                                fallbackMAC: manualMAC,
                                sonyPSK: manualSonyPSK
                            )
                            if ok {
                                manualIP = ""
                                manualName = ""
                                manualMAC = ""
                                manualSonyPSK = ""
                                dismiss()
                            }
                        }
                    } label: {
                        HStack(spacing: 8) {
                            if viewModel.isFetchingManualDevice {
                                ProgressView()
                                    .controlSize(.small)
                                    .tint(.white)
                            } else {
                                Image(systemName: "checkmark.circle.fill")
                            }
                            Text("Проверить и добавить")
                                .font(.subheadline.weight(.semibold))
                        }
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                    }
                    .buttonStyle(
                        LiquidGlassButtonStyle(
                            shape: RoundedRectangle(cornerRadius: 14, style: .continuous),
                            tint: GlassPalette.accentCyan.opacity(0.28)
                        )
                    )
                    .disabled(manualIP.trimmingCharacters(in: .whitespaces).isEmpty || viewModel.isFetchingManualDevice)

                    if viewModel.manualEntryError != nil && TVDevice.isValidIPv4(manualIP) {
                        Button {
                            let chosenBrand = selectedBrand ?? .samsung
                            let ok = viewModel.saveOfflineDeviceManually(
                                ipAddress: manualIP,
                                brand: chosenBrand,
                                name: manualName,
                                model: chosenBrand.displayName,
                                macAddress: manualMAC,
                                sonyPSK: manualSonyPSK
                            )
                            if ok {
                                manualIP = ""
                                manualName = ""
                                manualMAC = ""
                                manualSonyPSK = ""
                                dismiss()
                            }
                        } label: {
                            Text("Без проверки")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .frame(height: 44)
                        }
                        .buttonStyle(LiquidGlassButtonStyle(shape: RoundedRectangle(cornerRadius: 14, style: .continuous)))
                    }
                }
            }
            .padding(14)
            .liquidGlass(in: RoundedRectangle(cornerRadius: 22, style: .continuous), shadowRadius: 10)
        }
    }

    private func brandChip(title: String, brand: TVBrand?) -> some View {
        let isSelected = selectedBrand == brand
        return Button {
            selectedBrand = brand
        } label: {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(isSelected ? .white : .white.opacity(0.62))
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background {
                    Capsule().fill(isSelected ? GlassPalette.accentCyan.opacity(0.32) : Color.white.opacity(0.08))
                }
                .overlay {
                    if isSelected {
                        Capsule().strokeBorder(GlassPalette.specularStroke, lineWidth: 0.8)
                    }
                }
        }
        .buttonStyle(.plain)
    }

    private func sectionHeader(_ title: String, icon: String) -> some View {
        Label(title, systemImage: icon)
            .font(.caption.weight(.bold))
            .textCase(.uppercase)
            .tracking(0.6)
            .foregroundStyle(.white.opacity(0.6))
            .padding(.leading, 4)
    }
}
