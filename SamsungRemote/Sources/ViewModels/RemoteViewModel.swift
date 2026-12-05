import Foundation
import Observation
import SwiftUI
import UIKit

@MainActor
@Observable
final class RemoteViewModel {
    private enum StorageKey {
        static let savedDevices = "samsung_remote_saved_devices_v1"
        static let activeDeviceId = "samsung_remote_active_device_id_v1"
        static let inputMode = "samsung_remote_input_mode_v1"
    }

    // MARK: - Persisted State

    var savedDevices: [TVDevice] = []
    var activeDeviceId: UUID?
    var inputMode: NavigationInputMode = .dpad {
        didSet {
            UserDefaults.standard.set(inputMode.rawValue, forKey: StorageKey.inputMode)
        }
    }

    // MARK: - Connection & Discovery State

    var connectionStatus: ConnectionStatus = .disconnected
    var isScanning: Bool = false
    var discoveredDevices: [TVDevice] = []
    var isFetchingManualDevice: Bool = false
    var manualEntryError: String?
    var installedTVApps: [InstalledTVApp] = []

    // MARK: - UI State

    var showKeyboardSheet: Bool = false
    var showDeviceSheet: Bool = false
    var showAllAppsSheet: Bool = false
    var keyboardMode: KeyboardInputMode = .direct
    var keyboardText: String = ""
    var autoFinishDirectInput: Bool = true
    var activeBanner: StatusBanner?
    var launchingAppID: String?

    // MARK: - Haptic Triggers

    var softHapticTrigger: Int = 0
    var mediumHapticTrigger: Int = 0
    var successHapticTrigger: Int = 0
    var errorHapticTrigger: Int = 0

    // MARK: - Services

    private let discoveryService = TVDiscoveryService()
    private var webSocketClient: SamsungWebSocketClient?
    private var bannerDismissTask: Task<Void, Never>?
    private var wakeConnectTask: Task<Void, Never>?
    private var backgroundTaskIdentifier: UIBackgroundTaskIdentifier = .invalid

    var activeDevice: TVDevice? {
        guard let activeDeviceId else { return savedDevices.first }
        return savedDevices.first(where: { $0.id == activeDeviceId }) ?? savedDevices.first
    }

    init() {
        loadPersistedState()
        self.webSocketClient = SamsungWebSocketClient { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handleSocketEvent(event)
            }
        }

        if let device = activeDevice {
            connect(to: device)
        }
    }

    // MARK: - Lifecycle (Preserve Live Connection Across App Switches)

    func handleScenePhaseChange(_ phase: ScenePhase) {
        switch phase {
        case .active:
            endBackgroundGraceTask()
            guard activeDevice != nil else { return }
            Task {
                await webSocketClient?.ensureConnected()
            }

        case .background:
            // Request brief background grace window so short app switches, Control Center,
            // and Lock Screen peeks do NOT drop the live WebSocket session.
            beginBackgroundGraceTask()

        case .inactive:
            break

        @unknown default:
            break
        }
    }

    private func beginBackgroundGraceTask() {
        guard backgroundTaskIdentifier == .invalid else { return }
        backgroundTaskIdentifier = UIApplication.shared.beginBackgroundTask(withName: "KeepSamsungTVSocket") { [weak self] in
            Task { @MainActor [weak self] in
                self?.endBackgroundGraceTask()
            }
        }
    }

    private func endBackgroundGraceTask() {
        guard backgroundTaskIdentifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTaskIdentifier)
        backgroundTaskIdentifier = .invalid
    }

    // MARK: - Connection Management

    func connect(to device: TVDevice) {
        wakeConnectTask?.cancel()
        activeDeviceId = device.id
        installedTVApps = []
        persistActiveDeviceID()

        let token = KeychainStore.loadToken(for: device)
        Task {
            await webSocketClient?.connect(to: device, token: token)
        }
    }

    func reconnectActiveDevice() {
        guard let device = activeDevice else {
            showDeviceSheet = true
            return
        }
        mediumHapticTrigger &+= 1
        connect(to: device)
    }

    func disconnect() {
        wakeConnectTask?.cancel()
        installedTVApps = []
        Task {
            await webSocketClient?.disconnect(userInitiated: true)
        }
    }

    func resetPairingToken(for device: TVDevice) {
        KeychainStore.deleteToken(for: device)
        showBanner("Токен сброшен. При подключении подтвердите запрос на экране ТВ.", tone: .info)
        if activeDevice?.id == device.id {
            connect(to: device)
        }
    }

    // MARK: - Power & Wake-on-LAN

    func handlePowerButtonTap() {
        guard let device = activeDevice else {
            showDeviceSheet = true
            return
        }

        mediumHapticTrigger &+= 1

        if connectionStatus == .connected {
            sendPowerKeyDirectly()
        } else {
            sendWakeOnLAN(for: device)
        }
    }

    func sendPowerKeyDirectly() {
        guard activeDevice != nil else {
            showDeviceSheet = true
            return
        }
        Task {
            let sent = await webSocketClient?.sendKey(.power) ?? false
            if sent {
                showBanner("Команда питания отправлена", tone: .info)
            } else {
                errorHapticTrigger &+= 1
                showBanner("Нет активного WebSocket-соединения", tone: .warning)
            }
        }
    }

    func sendWakeOnLAN(for device: TVDevice? = nil) {
        guard let target = device ?? activeDevice else {
            showDeviceSheet = true
            return
        }

        wakeConnectTask?.cancel()
        connectionStatus = .wakingUp

        wakeConnectTask = Task {
            do {
                try await WakeOnLANService.wake(
                    macAddress: target.macAddress,
                    tvIPAddress: target.ipAddress
                )
                successHapticTrigger &+= 1
                showBanner("Magic Packet отправлен на \(target.macAddress ?? "ТВ")", tone: .success)

                // Wait for Tizen Wi-Fi stack & port 8002 to come online, then connect.
                try? await Task.sleep(for: .seconds(2.2))
                guard !Task.isCancelled else { return }
                let token = KeychainStore.loadToken(for: target)
                await webSocketClient?.connect(to: target, token: token)
            } catch {
                errorHapticTrigger &+= 1
                connectionStatus = .disconnected
                showBanner(error.localizedDescription, tone: .error, duration: 4.5)
            }
        }
    }

    // MARK: - Remote Commands

    func sendKey(_ key: RemoteKey, strongHaptic: Bool = false) {
        guard activeDevice != nil else {
            showDeviceSheet = true
            return
        }

        if strongHaptic {
            mediumHapticTrigger &+= 1
        } else {
            softHapticTrigger &+= 1
        }

        Task {
            let ok = await webSocketClient?.sendKey(key) ?? false
            if !ok {
                handleOfflineCommandAttempt()
            }
        }
    }

    // MARK: - Keyboard Commands

    func sendDirectText(_ text: String, finishInput: Bool? = nil) {
        guard activeDevice != nil else {
            showDeviceSheet = true
            return
        }

        let shouldFinish = finishInput ?? autoFinishDirectInput
        mediumHapticTrigger &+= 1

        Task {
            let ok = await webSocketClient?.sendInputString(text, finishInput: shouldFinish) ?? false
            if ok {
                successHapticTrigger &+= 1
                showBanner(shouldFinish ? "Текст отправлен на ТВ" : "Поле ввода обновлено", tone: .success, duration: 1.8)
            } else {
                handleOfflineCommandAttempt()
            }
        }
    }

    func syncLiveText(_ text: String) {
        guard connectionStatus == .connected else { return }
        Task {
            _ = await webSocketClient?.sendInputString(text, finishInput: false)
        }
    }

    func sendInputEnd() {
        mediumHapticTrigger &+= 1
        Task {
            let ok = await webSocketClient?.sendInputEnd() ?? false
            if !ok {
                handleOfflineCommandAttempt()
            }
        }
    }

    func pasteFromClipboard(andSend: Bool = false) {
        guard let clip = UIPasteboard.general.string, !clip.isEmpty else {
            errorHapticTrigger &+= 1
            showBanner("Буфер обмена iPhone пуст", tone: .warning, duration: 2.0)
            return
        }
        keyboardText = clip
        softHapticTrigger &+= 1
        if andSend {
            sendDirectText(clip, finishInput: autoFinishDirectInput)
        } else if keyboardMode == .commands {
            syncLiveText(clip)
        }
    }

    func clearKeyboardField() {
        keyboardText = ""
        softHapticTrigger &+= 1
        if connectionStatus == .connected {
            Task {
                _ = await webSocketClient?.sendInputString("", finishInput: false)
            }
        }
    }

    // MARK: - Tizen Apps (Dynamic TV Matching + Multi-Strategy Launch)

    func refreshInstalledApps() {
        guard connectionStatus == .connected else { return }
        Task {
            await webSocketClient?.requestInstalledApps()
        }
    }

    func matchedInstalledApp(for preset: TizenApp) -> InstalledTVApp? {
        guard !installedTVApps.isEmpty else { return nil }
        let candidateIDs = [preset.appId] + preset.fallbackAppIds

        if let byExactID = installedTVApps.first(where: { candidateIDs.contains($0.appId) }) {
            return byExactID
        }

        return installedTVApps.first { installed in
            let lowered = installed.name.lowercased()
            return preset.matchKeywords.contains { lowered.contains($0) }
        }
    }

    func launchApp(_ app: TizenApp) {
        guard let device = activeDevice else {
            showDeviceSheet = true
            return
        }
        mediumHapticTrigger &+= 1
        launchingAppID = app.id

        let matched = matchedInstalledApp(for: app)
        var candidatePairs: [(appId: String, type: TizenApp.LaunchType)] = []

        if let matched {
            candidatePairs.append((matched.appId, matched.launchType))
            let opposite: TizenApp.LaunchType = matched.launchType == .deepLink ? .native : .deepLink
            candidatePairs.append((matched.appId, opposite))
        }

        candidatePairs.append((app.appId, app.launchType))
        let alternatePrimary: TizenApp.LaunchType = app.launchType == .deepLink ? .native : .deepLink
        candidatePairs.append((app.appId, alternatePrimary))

        for fallbackId in app.fallbackAppIds {
            candidatePairs.append((fallbackId, app.launchType))
            candidatePairs.append((fallbackId, alternatePrimary))
        }

        // Deduplicate while preserving order.
        var seen = Set<String>()
        let uniqueCandidates = candidatePairs.filter { pair in
            seen.insert("\(pair.appId)|\(pair.type.rawValue)").inserted
        }

        Task {
            defer {
                if launchingAppID == app.id {
                    launchingAppID = nil
                }
            }

            let launched = await executeLaunchCandidates(
                candidates: uniqueCandidates,
                deviceIP: device.ipAddress
            )

            if launched {
                successHapticTrigger &+= 1
                showBanner("Запуск \(matched?.name ?? app.name)…", tone: .success, duration: 2.0)
            } else {
                errorHapticTrigger &+= 1
                showBanner("Не удалось запустить \(app.name). Убедитесь, что приложение установлено на ТВ.", tone: .error, duration: 3.2)
            }
        }
    }

    func launchInstalledApp(_ installed: InstalledTVApp) {
        guard let device = activeDevice else {
            showDeviceSheet = true
            return
        }
        mediumHapticTrigger &+= 1
        launchingAppID = installed.id

        let opposite: TizenApp.LaunchType = installed.launchType == .deepLink ? .native : .deepLink
        let candidates: [(appId: String, type: TizenApp.LaunchType)] = [
            (installed.appId, installed.launchType),
            (installed.appId, opposite)
        ]

        Task {
            defer {
                if launchingAppID == installed.id {
                    launchingAppID = nil
                }
            }

            let launched = await executeLaunchCandidates(
                candidates: candidates,
                deviceIP: device.ipAddress
            )

            if launched {
                successHapticTrigger &+= 1
                showBanner("Запуск \(installed.name)…", tone: .success, duration: 2.0)
            } else {
                errorHapticTrigger &+= 1
                showBanner("Не удалось запустить \(installed.name).", tone: .error)
            }
        }
    }

    private func executeLaunchCandidates(
        candidates: [(appId: String, type: TizenApp.LaunchType)],
        deviceIP: String
    ) async -> Bool {
        if connectionStatus == .connected, let client = webSocketClient {
            for candidate in candidates {
                let result = await client.launchApp(appId: candidate.appId, launchType: candidate.type)
                switch result {
                case .confirmed, .sentNoAck:
                    return true
                case .failed:
                    continue
                }
            }
        }

        // REST fallback (HTTPS 8002 + HTTP 8001) using unique appIds.
        var seenIDs = Set<String>()
        for candidate in candidates where seenIDs.insert(candidate.appId).inserted {
            if await discoveryService.launchAppViaREST(ipAddress: deviceIP, appId: candidate.appId) {
                return true
            }
        }

        return false
    }

    // MARK: - Discovery & Paired TV Management

    func startDiscovery() {
        guard !isScanning else { return }
        isScanning = true
        discoveredDevices = []
        manualEntryError = nil

        Task {
            let results = await discoveryService.discoverTVs(timeoutSeconds: 3.2)
            discoveredDevices = results
            isScanning = false
            if results.isEmpty {
                showBanner("ТВ не найдены по SSDP — введите IP вручную.", tone: .info, duration: 3.0)
            } else {
                successHapticTrigger &+= 1
            }
        }
    }

    func addOrUpdateDeviceByIP(ipAddress: String, fallbackName: String = "", fallbackMAC: String = "") async -> Bool {
        let trimmedIP = ipAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        manualEntryError = nil

        guard TVDevice.isValidIPv4(trimmedIP) else {
            manualEntryError = DiscoveryError.invalidIPAddress.localizedDescription
            errorHapticTrigger &+= 1
            return false
        }

        isFetchingManualDevice = true
        defer { isFetchingManualDevice = false }

        do {
            let fetched = try await discoveryService.fetchDeviceInfo(ipAddress: trimmedIP)
            var merged = fetched
            if merged.macAddress == nil, let manualMAC = TVDevice.normalizeMAC(fallbackMAC) {
                merged.macAddress = manualMAC
            }
            if !fallbackName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                merged.name = fallbackName.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            saveAndSelectDevice(merged)
            successHapticTrigger &+= 1
            return true
        } catch {
            manualEntryError = error.localizedDescription
            errorHapticTrigger &+= 1
            return false
        }
    }

    func saveOfflineDeviceManually(ipAddress: String, name: String, model: String, macAddress: String) -> Bool {
        let trimmedIP = ipAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        manualEntryError = nil

        guard TVDevice.isValidIPv4(trimmedIP) else {
            manualEntryError = DiscoveryError.invalidIPAddress.localizedDescription
            errorHapticTrigger &+= 1
            return false
        }

        let trimmedMAC = macAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedMAC = TVDevice.normalizeMAC(trimmedMAC)
        if !trimmedMAC.isEmpty && normalizedMAC == nil {
            manualEntryError = "Некорректный MAC-адрес. Формат: AA:BB:CC:DD:EE:FF"
            errorHapticTrigger &+= 1
            return false
        }

        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines)

        let device = TVDevice(
            name: cleanName.isEmpty ? "Samsung DU8000" : cleanName,
            modelName: cleanModel.isEmpty ? "UE55DU8000UXCE" : cleanModel,
            ipAddress: trimmedIP,
            macAddress: normalizedMAC
        )
        saveAndSelectDevice(device)
        successHapticTrigger &+= 1
        return true
    }

    func saveAndSelectDevice(_ device: TVDevice) {
        let resolved: TVDevice
        if let existingIndex = savedDevices.firstIndex(where: {
            ($0.tvUUID != nil && $0.tvUUID == device.tvUUID) || $0.ipAddress == device.ipAddress
        }) {
            var existing = savedDevices[existingIndex]
            existing.ipAddress = device.ipAddress
            existing.name = device.name
            existing.modelName = device.modelName
            existing.tvUUID = device.tvUUID ?? existing.tvUUID
            existing.macAddress = device.macAddress ?? existing.macAddress
            existing.osVersion = device.osVersion ?? existing.osVersion
            savedDevices[existingIndex] = existing
            resolved = existing
        } else {
            savedDevices.insert(device, at: 0)
            resolved = device
        }

        persistSavedDevices()
        connect(to: resolved)
    }

    func refreshMetadata(for device: TVDevice) async {
        guard let fetched = try? await discoveryService.fetchDeviceInfo(ipAddress: device.ipAddress) else {
            showBanner("Не удалось обновить данные с \(device.ipAddress):8001", tone: .warning)
            return
        }
        guard let index = savedDevices.firstIndex(where: { $0.id == device.id }) else { return }
        savedDevices[index].name = fetched.name
        savedDevices[index].modelName = fetched.modelName
        savedDevices[index].tvUUID = fetched.tvUUID ?? savedDevices[index].tvUUID
        savedDevices[index].macAddress = fetched.macAddress ?? savedDevices[index].macAddress
        savedDevices[index].osVersion = fetched.osVersion ?? savedDevices[index].osVersion
        persistSavedDevices()
        showBanner("Данные обновлены (MAC: \(savedDevices[index].macAddress ?? "—"))", tone: .success)
    }

    func updateMACAddress(_ mac: String, for device: TVDevice) -> Bool {
        guard let normalized = TVDevice.normalizeMAC(mac) else {
            errorHapticTrigger &+= 1
            showBanner("Неверный формат MAC (нужно AA:BB:CC:DD:EE:FF)", tone: .error)
            return false
        }
        guard let index = savedDevices.firstIndex(where: { $0.id == device.id }) else { return false }
        savedDevices[index].macAddress = normalized
        persistSavedDevices()
        successHapticTrigger &+= 1
        showBanner("MAC-адрес сохранён для Wake-on-LAN", tone: .success)
        return true
    }

    func removeDevice(_ device: TVDevice) {
        let wasActive = activeDevice?.id == device.id
        KeychainStore.deleteToken(for: device)
        savedDevices.removeAll { $0.id == device.id }
        persistSavedDevices()

        if wasActive {
            if let next = savedDevices.first {
                connect(to: next)
            } else {
                activeDeviceId = nil
                persistActiveDeviceID()
                disconnect()
            }
        }
    }

    func hasSavedToken(for device: TVDevice) -> Bool {
        guard let token = KeychainStore.loadToken(for: device) else { return false }
        return !token.isEmpty
    }

    // MARK: - Socket Event Handling

    private func handleSocketEvent(_ event: WebSocketClientEvent) {
        switch event {
        case .statusChanged(let newStatus):
            let previous = connectionStatus
            connectionStatus = newStatus

            if newStatus == .connected && previous != .connected {
                successHapticTrigger &+= 1
                markActiveDeviceConnected()
                autoEnrichActiveDeviceIfNeeded()
            } else if newStatus == .unauthorized {
                errorHapticTrigger &+= 1
                showBanner(
                    "Доступ запрещён на ТВ. Откройте Настройки → Общие → Диспетчер внешних устройств → Список устройств.",
                    tone: .error,
                    duration: 5.5
                )
            }

        case .tokenReceived(_, let token):
            if let device = activeDevice {
                KeychainStore.saveToken(token, for: device)
            }
            showBanner("ТВ сопряжён, токен сохранён в Keychain", tone: .success, duration: 2.5)

        case .installedAppsLoaded(let apps):
            installedTVApps = apps

        case .messageError(let text):
            errorHapticTrigger &+= 1
            showBanner(text, tone: .warning, duration: 3.5)
        }
    }

    private func markActiveDeviceConnected() {
        guard let activeId = activeDevice?.id,
              let index = savedDevices.firstIndex(where: { $0.id == activeId }) else { return }
        savedDevices[index].lastConnectedAt = Date()
        persistSavedDevices()
    }

    private func autoEnrichActiveDeviceIfNeeded() {
        guard let device = activeDevice, device.macAddress == nil else { return }
        Task {
            guard let fetched = try? await discoveryService.fetchDeviceInfo(ipAddress: device.ipAddress),
                  let index = savedDevices.firstIndex(where: { $0.id == device.id }) else { return }
            savedDevices[index].macAddress = fetched.macAddress ?? savedDevices[index].macAddress
            savedDevices[index].modelName = fetched.modelName
            savedDevices[index].tvUUID = fetched.tvUUID ?? savedDevices[index].tvUUID
            savedDevices[index].osVersion = fetched.osVersion ?? savedDevices[index].osVersion
            persistSavedDevices()
        }
    }

    private func handleOfflineCommandAttempt() {
        errorHapticTrigger &+= 1
        switch connectionStatus {
        case .awaitingApproval:
            showBanner("Нажмите «Разрешить» на экране телевизора", tone: .warning, duration: 2.5)
        case .wakingUp:
            showBanner("Телевизор ещё включается…", tone: .info, duration: 2.0)
        default:
            showBanner("ТВ не в сети. Нажмите Power для включения (WoL).", tone: .warning, duration: 2.5)
        }
    }

    // MARK: - Banner Helper

    func showBanner(_ message: String, tone: StatusBanner.Tone, duration: Double = 2.8) {
        bannerDismissTask?.cancel()
        withAnimation(.snappy(duration: 0.25)) {
            activeBanner = StatusBanner(message: message, tone: tone)
        }
        bannerDismissTask = Task {
            try? await Task.sleep(for: .seconds(duration))
            guard !Task.isCancelled else { return }
            withAnimation(.snappy(duration: 0.25)) {
                activeBanner = nil
            }
        }
    }

    // MARK: - Persistence

    private func loadPersistedState() {
        if let data = UserDefaults.standard.data(forKey: StorageKey.savedDevices),
           let decoded = try? JSONDecoder().decode([TVDevice].self, from: data) {
            savedDevices = decoded
        }

        if let idString = UserDefaults.standard.string(forKey: StorageKey.activeDeviceId),
           let parsed = UUID(uuidString: idString) {
            activeDeviceId = parsed
        } else {
            activeDeviceId = savedDevices.first?.id
        }

        if let rawMode = UserDefaults.standard.string(forKey: StorageKey.inputMode),
           let parsedMode = NavigationInputMode(rawValue: rawMode) {
            inputMode = parsedMode
        }
    }

    private func persistSavedDevices() {
        guard let data = try? JSONEncoder().encode(savedDevices) else { return }
        UserDefaults.standard.set(data, forKey: StorageKey.savedDevices)
    }

    private func persistActiveDeviceID() {
        if let id = activeDeviceId {
            UserDefaults.standard.set(id.uuidString, forKey: StorageKey.activeDeviceId)
        } else {
            UserDefaults.standard.removeObject(forKey: StorageKey.activeDeviceId)
        }
    }
}
