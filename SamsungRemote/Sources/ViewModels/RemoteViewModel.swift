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
    var showSonyPinPrompt: Bool = false
    var sonyPinInput: String = ""
    var showAndroidTVPinPrompt: Bool = false
    var androidTVPinInput: String = ""
    var androidTVPairingError: String?
    var isSubmittingAndroidTVCode: Bool = false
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
    private var samsungClient: SamsungWebSocketClient?
    private var lgClient: LGWebOSClient?
    private var yasinClient: YasinTVClient?
    private var rokuClient: RokuECPClient?
    private var sonyClient: SonyBraviaClient?
    private var philipsClient: PhilipsJointSpaceClient?
    private var dialClient: DIALClient?

    private var bannerDismissTask: Task<Void, Never>?
    private var wakeConnectTask: Task<Void, Never>?
    private var backgroundTaskIdentifier: UIBackgroundTaskIdentifier = .invalid

    var activeDevice: TVDevice? {
        guard let activeDeviceId else { return savedDevices.first }
        return savedDevices.first(where: { $0.id == activeDeviceId }) ?? savedDevices.first
    }

    init() {
        loadPersistedState()

        let eventHandler: @Sendable (WebSocketClientEvent) -> Void = { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handleSocketEvent(event)
            }
        }

        self.samsungClient = SamsungWebSocketClient(onEvent: eventHandler)
        self.lgClient = LGWebOSClient(onEvent: eventHandler)
        self.yasinClient = YasinTVClient(onEvent: eventHandler)
        self.rokuClient = RokuECPClient(onEvent: eventHandler)
        self.sonyClient = SonyBraviaClient(onEvent: eventHandler)
        self.philipsClient = PhilipsJointSpaceClient(onEvent: eventHandler)
        self.dialClient = DIALClient(onEvent: eventHandler)

        if let device = activeDevice {
            connect(to: device)
        }

        // Automatically scan the Wi-Fi network for all Smart TVs on launch.
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(280))
            await self?.performDiscovery(autoAddFound: true, autoConnectIfNeeded: true, silentIfEmpty: true)
        }
    }

    // MARK: - Lifecycle (Preserve Live Connection Across App Switches)

    func handleScenePhaseChange(_ phase: ScenePhase) {
        switch phase {
        case .active:
            endBackgroundGraceTask()
            if savedDevices.isEmpty {
                startDiscovery(silent: true, autoAddFound: true)
                return
            }
            guard let device = activeDevice else { return }
            Task {
                switch device.brand {
                case .samsung:
                    await samsungClient?.ensureConnected()
                case .lg:
                    await lgClient?.ensureConnected()
                case .yasin:
                    await yasinClient?.ensureConnected()
                case .roku:
                    await rokuClient?.ensureConnected()
                case .sony:
                    await sonyClient?.ensureConnected()
                case .philips:
                    await philipsClient?.ensureConnected()
                case .dial:
                    await dialClient?.ensureConnected()
                }
            }

        case .background:
            beginBackgroundGraceTask()

        case .inactive:
            break

        @unknown default:
            break
        }
    }

    private func beginBackgroundGraceTask() {
        guard backgroundTaskIdentifier == .invalid else { return }
        backgroundTaskIdentifier = UIApplication.shared.beginBackgroundTask(withName: "KeepSmartTVSocket") { [weak self] in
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

    func connect(to device: TVDevice, forcePairing: Bool = false) {
        wakeConnectTask?.cancel()
        activeDeviceId = device.id
        installedTVApps = []
        persistActiveDeviceID()

        let token = KeychainStore.loadToken(for: device)

        Task {
            await disconnectAllClientsSilently(except: device.brand)

            switch device.brand {
            case .samsung:
                await samsungClient?.connect(to: device, token: token)
            case .lg:
                await lgClient?.connect(to: device, clientKey: token)
            case .yasin:
                await yasinClient?.connect(to: device, storedToken: token, forcePairing: forcePairing)
            case .roku:
                await rokuClient?.connect(to: device)
            case .sony:
                await sonyClient?.connect(to: device, storedAuthCookie: token)
            case .philips:
                await philipsClient?.connect(to: device)
            case .dial:
                await dialClient?.connect(to: device, forcePairing: forcePairing)
            }
        }
    }

    private func disconnectAllClientsSilently(except brand: TVBrand?) async {
        if brand != .samsung { await samsungClient?.disconnect(userInitiated: true) }
        if brand != .lg { await lgClient?.disconnect(userInitiated: true) }
        if brand != .yasin { await yasinClient?.disconnect(userInitiated: true) }
        if brand != .roku { await rokuClient?.disconnect() }
        if brand != .sony { await sonyClient?.disconnect() }
        if brand != .philips { await philipsClient?.disconnect() }
        if brand != .dial { await dialClient?.disconnect() }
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
            await disconnectAllClientsSilently(except: nil)
        }
    }

    func resetPairingToken(for device: TVDevice) {
        KeychainStore.deleteToken(for: device)
        KeychainStore.deleteToken(for: "androidtv_paired_\(device.ipAddress)")
        showBanner("Сопряжение сброшено. На экране ТВ появится запрос разрешения.", tone: .info)
        if activeDevice?.id == device.id {
            connect(to: device, forcePairing: true)
        }
    }

    func requestPairing(for device: TVDevice) {
        KeychainStore.deleteToken(for: "androidtv_paired_\(device.ipAddress)")
        if device.brand == .samsung || device.brand == .lg || device.brand == .sony {
            KeychainStore.deleteToken(for: device)
        }
        connect(to: device, forcePairing: true)
    }

    func submitSonyPairingPIN(_ pin: String) {
        sonyPinInput = ""
        showSonyPinPrompt = false
        Task {
            let ok = await sonyClient?.submitPairingPIN(pin) ?? false
            if ok {
                successHapticTrigger &+= 1
                showBanner("Sony Bravia сопряжён", tone: .success)
            } else {
                errorHapticTrigger &+= 1
            }
        }
    }

    func submitAndroidTVPairingCode(_ code: String) {
        guard let device = activeDevice, !isSubmittingAndroidTVCode else { return }
        androidTVPairingError = nil
        isSubmittingAndroidTVCode = true

        Task {
            defer { isSubmittingAndroidTVCode = false }
            let result: AndroidTVPairingSubmitResult
            switch device.brand {
            case .yasin:
                result = await yasinClient?.submitPairingCode(code) ?? .failed("Клиент Yasin не готов")
            case .dial:
                result = await dialClient?.submitPairingCode(code) ?? .failed("Клиент Android TV не готов")
            default:
                result = .failed("Неподдерживаемый тип ТВ")
            }

            switch result {
            case .success:
                androidTVPinInput = ""
                androidTVPairingError = nil
                showAndroidTVPinPrompt = false
                successHapticTrigger &+= 1
                showBanner("Телевизор подключён и сопряжён!", tone: .success, duration: 3.0)
            case .invalidCode(let msg):
                errorHapticTrigger &+= 1
                androidTVPairingError = msg
            case .failed(let msg):
                errorHapticTrigger &+= 1
                androidTVPairingError = msg
            }
        }
    }

    func cancelAndroidTVPairing() {
        showAndroidTVPinPrompt = false
        androidTVPinInput = ""
        androidTVPairingError = nil
        guard let device = activeDevice else { return }
        Task {
            switch device.brand {
            case .yasin:
                await yasinClient?.cancelPairing()
            case .dial:
                await dialClient?.cancelPairing()
            default:
                break
            }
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
        guard let device = activeDevice else {
            showDeviceSheet = true
            return
        }
        Task {
            let sent = await dispatchKey(.power, for: device)
            if sent {
                showBanner("Команда питания отправлена", tone: .info)
            } else {
                errorHapticTrigger &+= 1
                showBanner("Нет активного подключения к \(device.name)", tone: .warning)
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
                showBanner("Magic Packet отправлен на \(target.macAddress ?? target.name)", tone: .success)

                try? await Task.sleep(for: .seconds(2.2))
                guard !Task.isCancelled else { return }
                connect(to: target)
            } catch {
                errorHapticTrigger &+= 1
                connectionStatus = .disconnected
                showBanner(error.localizedDescription, tone: .error, duration: 4.5)
            }
        }
    }

    // MARK: - Remote Commands

    func sendKey(_ key: RemoteKey, strongHaptic: Bool = false) {
        guard let device = activeDevice else {
            showDeviceSheet = true
            return
        }

        if strongHaptic {
            mediumHapticTrigger &+= 1
        } else {
            softHapticTrigger &+= 1
        }

        Task {
            let ok = await dispatchKey(key, for: device)
            if !ok {
                handleOfflineCommandAttempt(for: device)
            }
        }
    }

    private func dispatchKey(_ key: RemoteKey, for device: TVDevice) async -> Bool {
        switch device.brand {
        case .samsung:
            return await samsungClient?.sendKey(key) ?? false
        case .lg:
            return await lgClient?.sendKey(key) ?? false
        case .yasin:
            return await yasinClient?.sendKey(key) ?? false
        case .roku:
            return await rokuClient?.sendKey(key) ?? false
        case .sony:
            return await sonyClient?.sendKey(key) ?? false
        case .philips:
            return await philipsClient?.sendKey(key) ?? false
        case .dial:
            return await dialClient?.sendKey(key) ?? false
        }
    }

    // MARK: - Keyboard Commands

    func sendDirectText(_ text: String, finishInput: Bool? = nil) {
        guard let device = activeDevice else {
            showDeviceSheet = true
            return
        }

        let shouldFinish = finishInput ?? autoFinishDirectInput
        mediumHapticTrigger &+= 1

        Task {
            let ok: Bool
            switch device.brand {
            case .samsung:
                ok = await samsungClient?.sendInputString(text, finishInput: shouldFinish) ?? false
            case .lg:
                ok = await lgClient?.sendInputString(text, finishInput: shouldFinish) ?? false
            case .yasin:
                ok = await yasinClient?.sendInputString(text, finishInput: shouldFinish) ?? false
            case .roku:
                ok = await rokuClient?.sendInputString(text, finishInput: shouldFinish) ?? false
            case .dial:
                ok = await dialClient?.sendInputString(text, finishInput: shouldFinish) ?? false
            case .sony, .philips:
                ok = false
            }

            if ok {
                successHapticTrigger &+= 1
                showBanner(shouldFinish ? "Текст отправлен на ТВ" : "Поле ввода обновлено", tone: .success, duration: 1.8)
            } else if !device.brand.supportsDirectKeyboard {
                errorHapticTrigger &+= 1
                showBanner("Прямой ввод текста не поддерживается этим протоколом — используйте навигацию.", tone: .warning, duration: 3.0)
            } else {
                handleOfflineCommandAttempt(for: device)
            }
        }
    }

    func syncLiveText(_ text: String) {
        guard connectionStatus == .connected, let device = activeDevice else { return }
        Task {
            switch device.brand {
            case .samsung:
                _ = await samsungClient?.sendInputString(text, finishInput: false)
            case .lg:
                _ = await lgClient?.sendInputString(text, finishInput: false)
            case .yasin:
                _ = await yasinClient?.sendInputString(text, finishInput: false)
            case .dial:
                _ = await dialClient?.sendInputString(text, finishInput: false)
            case .roku, .sony, .philips:
                break
            }
        }
    }

    func sendInputEnd() {
        guard let device = activeDevice else { return }
        mediumHapticTrigger &+= 1
        Task {
            let ok: Bool
            switch device.brand {
            case .samsung:
                ok = await samsungClient?.sendInputEnd() ?? false
            case .lg:
                ok = await lgClient?.sendInputEnd() ?? false
            case .yasin:
                ok = await yasinClient?.sendInputEnd() ?? false
            case .roku:
                ok = await rokuClient?.sendInputEnd() ?? false
            case .dial:
                ok = await dialClient?.sendInputEnd() ?? false
            default:
                ok = await dispatchKey(.enter, for: device)
            }
            if !ok {
                handleOfflineCommandAttempt(for: device)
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
        guard connectionStatus == .connected, let device = activeDevice else { return }
        Task {
            switch device.brand {
            case .samsung:
                _ = await samsungClient?.sendInputString("", finishInput: false)
            case .lg:
                _ = await lgClient?.sendInputString("", finishInput: false)
            case .yasin:
                _ = await yasinClient?.sendInputString("", finishInput: false)
            case .dial:
                _ = await dialClient?.sendInputString("", finishInput: false)
            default:
                break
            }
        }
    }

    // MARK: - Multi-Brand App Launching

    func refreshInstalledApps() {
        guard connectionStatus == .connected, let device = activeDevice else { return }
        Task {
            switch device.brand {
            case .samsung:
                await samsungClient?.requestInstalledApps()
            case .lg:
                await lgClient?.requestInstalledApps()
            case .yasin:
                await yasinClient?.requestInstalledApps()
            case .roku:
                await rokuClient?.requestInstalledApps()
            case .sony:
                await sonyClient?.requestInstalledApps()
            case .philips:
                await philipsClient?.requestInstalledApps()
            case .dial:
                break
            }
        }
    }

    func matchedInstalledApp(for preset: TizenApp, brand: TVBrand) -> InstalledTVApp? {
        guard !installedTVApps.isEmpty else { return nil }
        let candidateIDs = preset.candidateAppIDs(for: brand)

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

        let matched = matchedInstalledApp(for: app, brand: device.brand)

        Task {
            defer {
                if launchingAppID == app.id {
                    launchingAppID = nil
                }
            }

            let launched: Bool
            switch device.brand {
            case .samsung:
                launched = await launchSamsungPreset(app, matched: matched, device: device)
            case .lg:
                launched = await launchLGPreset(app, matched: matched, device: device)
            case .yasin:
                let res = await yasinClient?.launchApp(app: app, matched: matched) ?? .failed(nil)
                launched = isSuccessResult(res)
            case .roku:
                launched = await launchRokuPreset(app, matched: matched, device: device)
            case .sony:
                launched = await launchSonyPreset(app, matched: matched, device: device)
            case .philips:
                launched = await launchPhilipsPreset(app, matched: matched, device: device)
            case .dial:
                let res = await dialClient?.launchApp(
                    dialAppNames: app.dialAppNames,
                    androidLinks: app.preferredAndroidAppLinks,
                    for: device
                ) ?? .failed(nil)
                launched = isSuccessResult(res)
            }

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

        Task {
            defer {
                if launchingAppID == installed.id {
                    launchingAppID = nil
                }
            }

            let launched: Bool
            switch device.brand {
            case .samsung:
                var ok = false
                if connectionStatus == .connected, let client = samsungClient {
                    let opposite: TizenApp.LaunchType = installed.launchType == .deepLink ? .native : .deepLink
                    let r1 = await client.launchApp(appId: installed.appId, launchType: installed.launchType)
                    if case .confirmed = r1 {
                        ok = true
                    } else if case .sentNoAck = r1 {
                        ok = await discoveryService.launchAppViaREST(ipAddress: device.ipAddress, appId: installed.appId) || true
                    } else {
                        let r2 = await client.launchApp(appId: installed.appId, launchType: opposite)
                        ok = isSuccessResult(r2)
                    }
                }
                if !ok {
                    ok = await discoveryService.launchAppViaREST(ipAddress: device.ipAddress, appId: installed.appId)
                }
                launched = ok

            case .lg:
                let r = await lgClient?.launchApp(appId: installed.appId) ?? .failed(nil)
                launched = isSuccessResult(r)

            case .yasin:
                let r = await yasinClient?.launchInstalledApp(installed) ?? .failed(nil)
                launched = isSuccessResult(r)

            case .roku:
                let r = await rokuClient?.launchApp(appId: installed.appId) ?? .failed(nil)
                launched = isSuccessResult(r)

            case .sony:
                let r = await sonyClient?.launchApp(uri: installed.appId) ?? .failed(nil)
                launched = isSuccessResult(r)

            case .philips:
                if let payload = installed.extraPayload {
                    let r = await philipsClient?.launchApp(intentPayloadJSON: payload) ?? .failed(nil)
                    launched = isSuccessResult(r)
                } else {
                    launched = false
                }

            case .dial:
                let link = installed.appId.contains("://") ? installed.appId : "market://launch?id=\(installed.appId)"
                let r = await dialClient?.launchApp(
                    dialAppNames: [installed.appId, installed.name],
                    androidLinks: [link],
                    for: device
                ) ?? .failed(nil)
                launched = isSuccessResult(r)
            }

            if launched {
                successHapticTrigger &+= 1
                showBanner("Запуск \(installed.name)…", tone: .success, duration: 2.0)
            } else {
                errorHapticTrigger &+= 1
                showBanner("Не удалось запустить \(installed.name).", tone: .error)
            }
        }
    }

    // MARK: - Brand-Specific Preset Launchers

    private func launchSamsungPreset(_ app: TizenApp, matched: InstalledTVApp?, device: TVDevice) async -> Bool {
        if let matched {
            if connectionStatus == .connected, let client = samsungClient {
                let res = await client.launchApp(appId: matched.appId, launchType: matched.launchType)
                switch res {
                case .confirmed:
                    return true
                case .sentNoAck:
                    // Also trigger REST if supported, but exact matched ID via WS is authoritative.
                    _ = await discoveryService.launchAppViaREST(ipAddress: device.ipAddress, appId: matched.appId)
                    return true
                case .failed:
                    let alt: TizenApp.LaunchType = matched.launchType == .deepLink ? .native : .deepLink
                    let res2 = await client.launchApp(appId: matched.appId, launchType: alt)
                    if isSuccessResult(res2) { return true }
                }
            }
            if await discoveryService.launchAppViaREST(ipAddress: device.ipAddress, appId: matched.appId) {
                return true
            }
        }

        // Probe or try candidate app IDs via REST and WebSocket when exact match isn't cached.
        let candidateIDs = app.candidateAppIDs(for: .samsung)

        for cid in candidateIDs {
            if await discoveryService.launchAppViaREST(ipAddress: device.ipAddress, appId: cid) {
                return true
            }
        }

        if connectionStatus == .connected, let client = samsungClient {
            // Check which candidate ID exists on the TV via port 8001 GET probe before blind WS launch.
            for cid in candidateIDs {
                if await discoveryService.isSamsungAppInstalled(ipAddress: device.ipAddress, appId: cid) {
                    let res = await client.launchApp(appId: cid, launchType: app.launchType)
                    if isSuccessResult(res) { return true }
                }
            }

            for cid in candidateIDs {
                let res = await client.launchApp(appId: cid, launchType: app.launchType)
                if case .confirmed = res { return true }
                if case .sentNoAck = res { return true }
                let alt: TizenApp.LaunchType = app.launchType == .deepLink ? .native : .deepLink
                let resAlt = await client.launchApp(appId: cid, launchType: alt)
                if case .confirmed = resAlt { return true }
            }
        }

        // Final fallback via universal DIAL
        let dialRes = await dialClient?.launchApp(dialAppNames: app.dialAppNames, for: device) ?? .failed(nil)
        return isSuccessResult(dialRes)
    }

    private func launchLGPreset(_ app: TizenApp, matched: InstalledTVApp?, device: TVDevice) async -> Bool {
        if let matched, let client = lgClient {
            let r = await client.launchApp(appId: matched.appId)
            if isSuccessResult(r) { return true }
        }
        if let client = lgClient {
            for cid in app.lgAppIds {
                let r = await client.launchApp(appId: cid)
                if isSuccessResult(r) { return true }
            }
        }
        let dialRes = await dialClient?.launchApp(dialAppNames: app.dialAppNames, for: device) ?? .failed(nil)
        return isSuccessResult(dialRes)
    }

    private func launchRokuPreset(_ app: TizenApp, matched: InstalledTVApp?, device: TVDevice) async -> Bool {
        if let matched, let client = rokuClient {
            let r = await client.launchApp(appId: matched.appId)
            if isSuccessResult(r) { return true }
        }
        if let client = rokuClient {
            for cid in app.rokuAppIds {
                let r = await client.launchApp(appId: cid)
                if isSuccessResult(r) { return true }
            }
        }
        let dialRes = await dialClient?.launchApp(dialAppNames: app.dialAppNames, for: device) ?? .failed(nil)
        return isSuccessResult(dialRes)
    }

    private func launchSonyPreset(_ app: TizenApp, matched: InstalledTVApp?, device: TVDevice) async -> Bool {
        if let matched, let client = sonyClient {
            let r = await client.launchApp(uri: matched.appId)
            if isSuccessResult(r) { return true }
        }
        let dialRes = await dialClient?.launchApp(dialAppNames: app.dialAppNames, for: device) ?? .failed(nil)
        return isSuccessResult(dialRes)
    }

    private func launchPhilipsPreset(_ app: TizenApp, matched: InstalledTVApp?, device: TVDevice) async -> Bool {
        if let matched, let payload = matched.extraPayload, let client = philipsClient {
            let r = await client.launchApp(intentPayloadJSON: payload)
            if isSuccessResult(r) { return true }
        }
        let dialRes = await dialClient?.launchApp(dialAppNames: app.dialAppNames, for: device) ?? .failed(nil)
        return isSuccessResult(dialRes)
    }

    private func isSuccessResult(_ result: AppLaunchResult) -> Bool {
        switch result {
        case .confirmed, .sentNoAck:
            return true
        case .failed:
            return false
        }
    }

    // MARK: - Discovery & Paired TV Management

    func startDiscovery(silent: Bool = false, autoAddFound: Bool = true) {
        guard !isScanning else { return }
        manualEntryError = nil

        Task {
            await performDiscovery(
                autoAddFound: autoAddFound,
                autoConnectIfNeeded: activeDevice == nil,
                silentIfEmpty: silent
            )
        }
    }

    private func performDiscovery(
        autoAddFound: Bool,
        autoConnectIfNeeded: Bool,
        silentIfEmpty: Bool
    ) async {
        guard !isScanning else { return }
        isScanning = true
        let hadSavedBefore = !savedDevices.isEmpty

        let results = await discoveryService.discoverTVs(timeoutSeconds: 3.2)
        discoveredDevices = results
        isScanning = false

        guard !results.isEmpty else {
            if !silentIfEmpty {
                showBanner("ТВ не найдены по Wi-Fi — добавьте IP вручную.", tone: .info, duration: 3.0)
            }
            return
        }

        var newlyAddedCount = 0
        var activeDeviceIPChanged = false
        var listChanged = false

        if autoAddFound {
            for found in results {
                if let existingIndex = matchingSavedDeviceIndex(for: found) {
                    var existing = savedDevices[existingIndex]
                    let oldIP = existing.ipAddress
                    existing.brand = found.brand
                    existing.ipAddress = found.ipAddress
                    existing.port = found.port ?? existing.port
                    existing.name = found.name
                    existing.modelName = found.modelName
                    existing.tvUUID = found.tvUUID ?? existing.tvUUID
                    existing.macAddress = found.macAddress ?? existing.macAddress
                    existing.osVersion = found.osVersion ?? existing.osVersion
                    existing.dialApplicationURL = found.dialApplicationURL ?? existing.dialApplicationURL

                    if existing != savedDevices[existingIndex] {
                        savedDevices[existingIndex] = existing
                        listChanged = true
                    }
                    if existing.id == activeDeviceId && oldIP != found.ipAddress {
                        activeDeviceIPChanged = true
                    }
                } else {
                    savedDevices.append(found)
                    newlyAddedCount += 1
                    listChanged = true
                }
            }
        }

        if deduplicateSavedDevices() {
            listChanged = true
        }

        if listChanged {
            persistSavedDevices()
        }

        if autoConnectIfNeeded, !hadSavedBefore, let first = savedDevices.first {
            successHapticTrigger &+= 1
            connect(to: first)
            if savedDevices.count > 1 {
                showBanner("Найдено ТВ в сети: \(savedDevices.count) • Выбран «\(first.name)»", tone: .success, duration: 3.6)
            } else {
                showBanner("Найден телевизор «\(first.name)»", tone: .success, duration: 2.8)
            }
            return
        }

        if activeDeviceIPChanged, let updatedActive = activeDevice {
            connect(to: updatedActive)
        }

        if newlyAddedCount > 0 {
            successHapticTrigger &+= 1
            showBanner("Автоматически найдено ТВ в сети: \(newlyAddedCount)", tone: .success, duration: 3.0)
        } else if !silentIfEmpty {
            successHapticTrigger &+= 1
        }
    }

    private func matchingSavedDeviceIndex(for found: TVDevice) -> Int? {
        if let foundUUID = found.tvUUID, !foundUUID.isEmpty,
           let idx = savedDevices.firstIndex(where: { $0.tvUUID == foundUUID && $0.brand == found.brand }) {
            return idx
        }
        if let foundMAC = found.macAddress, !foundMAC.isEmpty,
           let idx = savedDevices.firstIndex(where: { $0.macAddress == foundMAC && $0.brand == found.brand }) {
            return idx
        }
        if let exactIdx = savedDevices.firstIndex(where: { $0.ipAddress == found.ipAddress && $0.brand == found.brand }) {
            return exactIdx
        }
        if found.brand != .dial,
           let upgradeDialIdx = savedDevices.firstIndex(where: { $0.ipAddress == found.ipAddress && $0.brand == .dial }) {
            return upgradeDialIdx
        }
        return nil
    }

    func addOrUpdateDeviceByIP(
        ipAddress: String,
        preferredBrand: TVBrand? = nil,
        fallbackName: String = "",
        fallbackMAC: String = "",
        sonyPSK: String = ""
    ) async -> Bool {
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
            let cleanPSK = sonyPSK.trimmingCharacters(in: .whitespacesAndNewlines)
            var merged = try await discoveryService.fetchDeviceInfo(
                ipAddress: trimmedIP,
                preferredBrand: preferredBrand,
                psk: cleanPSK.isEmpty ? nil : cleanPSK
            )
            if merged.macAddress == nil, let manualMAC = TVDevice.normalizeMAC(fallbackMAC) {
                merged.macAddress = manualMAC
            }
            if !fallbackName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                merged.name = fallbackName.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if !cleanPSK.isEmpty {
                merged.psk = cleanPSK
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

    func saveOfflineDeviceManually(
        ipAddress: String,
        brand: TVBrand,
        name: String,
        model: String,
        macAddress: String,
        sonyPSK: String = ""
    ) -> Bool {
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
        let cleanPSK = sonyPSK.trimmingCharacters(in: .whitespacesAndNewlines)

        let device = TVDevice(
            brand: brand,
            name: cleanName.isEmpty ? "\(brand.displayName) TV" : cleanName,
            modelName: cleanModel.isEmpty ? brand.displayName : cleanModel,
            ipAddress: trimmedIP,
            macAddress: normalizedMAC,
            psk: cleanPSK.isEmpty ? nil : cleanPSK
        )
        saveAndSelectDevice(device)
        successHapticTrigger &+= 1
        return true
    }

    func saveAndSelectDevice(_ device: TVDevice) {
        let resolved: TVDevice
        if let existingIndex = savedDevices.firstIndex(where: {
            ($0.tvUUID != nil && $0.tvUUID == device.tvUUID && $0.brand == device.brand) ||
            ($0.ipAddress == device.ipAddress && $0.brand == device.brand)
        }) {
            var existing = savedDevices[existingIndex]
            existing.brand = device.brand
            existing.ipAddress = device.ipAddress
            existing.name = device.name
            existing.modelName = device.modelName
            existing.port = device.port ?? existing.port
            existing.tvUUID = device.tvUUID ?? existing.tvUUID
            existing.macAddress = device.macAddress ?? existing.macAddress
            existing.osVersion = device.osVersion ?? existing.osVersion
            existing.dialApplicationURL = device.dialApplicationURL ?? existing.dialApplicationURL
            existing.psk = device.psk ?? existing.psk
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
        guard let fetched = try? await discoveryService.fetchDeviceInfo(
            ipAddress: device.ipAddress,
            preferredBrand: device.brand,
            psk: device.psk
        ) else {
            showBanner("Не удалось обновить данные с \(device.ipAddress)", tone: .warning)
            return
        }
        guard let index = savedDevices.firstIndex(where: { $0.id == device.id }) else { return }
        savedDevices[index].name = fetched.name
        savedDevices[index].modelName = fetched.modelName
        savedDevices[index].port = fetched.port ?? savedDevices[index].port
        savedDevices[index].tvUUID = fetched.tvUUID ?? savedDevices[index].tvUUID
        savedDevices[index].macAddress = fetched.macAddress ?? savedDevices[index].macAddress
        savedDevices[index].osVersion = fetched.osVersion ?? savedDevices[index].osVersion
        savedDevices[index].dialApplicationURL = fetched.dialApplicationURL ?? savedDevices[index].dialApplicationURL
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
        KeychainStore.deleteToken(for: "androidtv_paired_\(device.ipAddress)")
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
        if let pairedMarker = KeychainStore.loadToken(for: "androidtv_paired_\(device.ipAddress)"),
           !pairedMarker.isEmpty {
            return true
        }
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
                    "Доступ отклонён на ТВ. Разрешите подключение в настройках телевизора.",
                    tone: .error,
                    duration: 5.5
                )
            }

        case .tokenReceived(_, let token):
            if let device = activeDevice {
                KeychainStore.saveToken(token, for: device)
            }
            showBanner("ТВ сопряжён, ключ сохранён в Keychain", tone: .success, duration: 2.5)

        case .installedAppsLoaded(let apps):
            installedTVApps = apps

        case .pinPairingRequired(let deviceID):
            let targetBrand = savedDevices.first(where: { $0.id == deviceID })?.brand ?? activeDevice?.brand
            if targetBrand == .sony {
                showSonyPinPrompt = true
            } else {
                androidTVPinInput = ""
                androidTVPairingError = nil
                showAndroidTVPinPrompt = true
            }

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
            guard let fetched = try? await discoveryService.fetchDeviceInfo(
                ipAddress: device.ipAddress,
                preferredBrand: device.brand,
                psk: device.psk
            ),
                  let index = savedDevices.firstIndex(where: { $0.id == device.id }) else { return }
            savedDevices[index].macAddress = fetched.macAddress ?? savedDevices[index].macAddress
            savedDevices[index].modelName = fetched.modelName
            savedDevices[index].tvUUID = fetched.tvUUID ?? savedDevices[index].tvUUID
            savedDevices[index].osVersion = fetched.osVersion ?? savedDevices[index].osVersion
            savedDevices[index].dialApplicationURL = fetched.dialApplicationURL ?? savedDevices[index].dialApplicationURL
            persistSavedDevices()
        }
    }

    private func handleOfflineCommandAttempt(for device: TVDevice) {
        errorHapticTrigger &+= 1
        if device.brand == .dial {
            showBanner("Режим DIAL: используйте кнопки запуска приложений внизу экрана.", tone: .info, duration: 2.8)
            return
        }
        if device.brand == .yasin && connectionStatus == .connected {
            showBanner("Yasin Cast: доступны громкость, медиа-кнопки и запуск приложений.", tone: .info, duration: 3.0)
            return
        }
        switch connectionStatus {
        case .awaitingApproval:
            showBanner("Подтвердите подключение на экране телевизора", tone: .warning, duration: 2.5)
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

        if deduplicateSavedDevices() {
            persistSavedDevices()
        }

        if let rawMode = UserDefaults.standard.string(forKey: StorageKey.inputMode),
           let parsedMode = NavigationInputMode(rawValue: rawMode) {
            inputMode = parsedMode
        }
    }

    @discardableResult
    private func deduplicateSavedDevices() -> Bool {
        var didChange = false
        let brandedIPs = Set(savedDevices.filter { $0.brand != .dial }.map(\.ipAddress))
        let beforeCount = savedDevices.count

        // Remove redundant .dial duplicates on the exact same IP when a branded entry (like Yasin) exists.
        savedDevices.removeAll { device in
            device.brand == .dial && brandedIPs.contains(device.ipAddress)
        }
        if savedDevices.count != beforeCount {
            didChange = true
        }

        if let activeId = activeDeviceId,
           !savedDevices.contains(where: { $0.id == activeId }) {
            activeDeviceId = savedDevices.first?.id
            persistActiveDeviceID()
            didChange = true
        }
        return didChange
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
