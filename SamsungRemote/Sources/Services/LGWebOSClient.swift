import Foundation
import Network

actor LGWebOSClient {
    private let onEvent: @Sendable (WebSocketClientEvent) -> Void

    private var activeDevice: TVDevice?
    private var savedClientKey: String?
    private var useSecurePort: Bool = true

    private var session: URLSession?
    private var socketTask: URLSessionWebSocketTask?
    private var pointerSession: URLSession?
    private var pointerTask: URLSessionWebSocketTask?

    private var receiveTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var pathMonitor: NWPathMonitor?

    private var connectionGeneration: UInt64 = 0
    private var reconnectAttempt: Int = 0
    private var consecutivePingFailures: Int = 0
    private var shouldAutoReconnect: Bool = false
    private var isRegistered: Bool = false
    private var lastActivityAt: ContinuousClock.Instant = .now

    private var nextRequestNumber: Int = 1
    private var pendingRequests: [String: CheckedContinuation<[String: Any], Never>] = [:]
    private var muteToggleState: Bool = false

    init(onEvent: @escaping @Sendable (WebSocketClientEvent) -> Void) {
        self.onEvent = onEvent
    }

    func connect(to device: TVDevice, clientKey: String?) {
        tearDownSocket(resetReconnect: true)
        activeDevice = device
        savedClientKey = (clientKey?.isEmpty == false) ? clientKey : nil
        useSecurePort = (device.port != 3000)
        shouldAutoReconnect = true
        reconnectAttempt = 0
        startPathMonitorIfNeeded()
        openSocket(isReconnect: false)
    }

    func disconnect(userInitiated: Bool = true) {
        if userInitiated {
            shouldAutoReconnect = false
            activeDevice = nil
            reconnectAttempt = 0
            stopPathMonitor()
        }
        tearDownSocket(resetReconnect: true)
        emit(.statusChanged(.disconnected))
    }

    func ensureConnected() async {
        guard activeDevice != nil, shouldAutoReconnect else { return }

        if isRegistered, socketTask != nil {
            let alive = await sendPingWithTimeout(seconds: 1.6)
            if alive {
                consecutivePingFailures = 0
                emit(.statusChanged(.connected))
                return
            }
        }

        reconnectAttempt = 0
        openSocket(isReconnect: false)
    }

    func sendKey(_ key: RemoteKey) async -> Bool {
        guard isRegistered else { return false }

        // Volume, channel, media, and power work directly over SSAP even if pointer socket isn't ready.
        switch key {
        case .volumeUp:
            return await sendSSAPRequest(uri: "ssap://audio/volumeUp") != nil
        case .volumeDown:
            return await sendSSAPRequest(uri: "ssap://audio/volumeDown") != nil
        case .mute:
            muteToggleState.toggle()
            return await sendSSAPRequest(uri: "ssap://audio/setMute", payload: ["mute": muteToggleState]) != nil
        case .channelUp:
            return await sendSSAPRequest(uri: "ssap://tv/channelUp") != nil
        case .channelDown:
            return await sendSSAPRequest(uri: "ssap://tv/channelDown") != nil
        case .play:
            return await sendSSAPRequest(uri: "ssap://media.controls/play") != nil
        case .pause:
            return await sendSSAPRequest(uri: "ssap://media.controls/pause") != nil
        case .stop:
            return await sendSSAPRequest(uri: "ssap://media.controls/stop") != nil
        case .rewind:
            return await sendSSAPRequest(uri: "ssap://media.controls/rewind") != nil
        case .fastForward:
            return await sendSSAPRequest(uri: "ssap://media.controls/fastForward") != nil
        case .power:
            return await sendSSAPRequest(uri: "ssap://system/turnOff") != nil
        default:
            break
        }

        // Navigation & UI buttons use LG's Pointer Input Socket.
        let buttonName: String = switch key {
        case .up: "UP"
        case .down: "DOWN"
        case .left: "LEFT"
        case .right: "RIGHT"
        case .enter: "ENTER"
        case .back: "BACK"
        case .home: "HOME"
        case .menu: "MENU"
        case .exit: "EXIT"
        case .info: "INFO"
        case .guide: "GUIDE"
        case .source: "LIST"
        case .channelList: "LIST"
        case .playBack: "PLAY"
        default: "ENTER"
        }

        if await sendPointerButton(buttonName) {
            return true
        }

        // Fallback if pointer socket temporarily closed.
        if key == .home {
            return await sendSSAPRequest(uri: "ssap://system.launcher/launch", payload: ["id": "com.webos.app.home"]) != nil
        }
        return false
    }

    func sendInputString(_ text: String, finishInput: Bool = false) async -> Bool {
        guard isRegistered else { return false }
        let ok = await sendSSAPRequest(
            uri: "ssap://com.webos.service.ime/insertText",
            payload: ["text": text, "replace": 0]
        ) != nil
        if ok && finishInput {
            try? await Task.sleep(for: .milliseconds(80))
            _ = await sendInputEnd()
        }
        return ok
    }

    func sendInputEnd() async -> Bool {
        guard isRegistered else { return false }
        return await sendSSAPRequest(uri: "ssap://com.webos.service.ime/sendEnterKey") != nil
    }

    func requestInstalledApps() async {
        guard isRegistered else { return }
        guard let response = await sendSSAPRequest(uri: "ssap://com.webos.applicationManager/listLaunchPoints", timeout: 4.0),
              let payload = response["payload"] as? [String: Any],
              let launchPoints = payload["launchPoints"] as? [[String: Any]] else {
            return
        }

        let apps: [InstalledTVApp] = launchPoints.compactMap { item in
            guard let id = item["id"] as? String, !id.isEmpty,
                  let title = item["title"] as? String, !title.isEmpty else {
                return nil
            }
            return InstalledTVApp(appId: id, name: title, appType: 4, isRunning: false)
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

        if !apps.isEmpty {
            emit(.installedAppsLoaded(apps))
        }
    }

    func launchApp(appId: String) async -> AppLaunchResult {
        guard isRegistered else { return .failed("LG TV не подключён") }
        guard let response = await sendSSAPRequest(
            uri: "ssap://system.launcher/launch",
            payload: ["id": appId],
            timeout: 3.5
        ) else {
            return .failed("Нет ответа от LG webOS")
        }

        if let payload = response["payload"] as? [String: Any],
           let returnValue = payload["returnValue"] as? Bool {
            if returnValue {
                return .confirmed
            } else {
                let errorText = payload["errorText"] as? String
                return .failed(errorText)
            }
        }
        return .sentNoAck
    }

    // MARK: - Connection Lifecycle

    private func openSocket(isReconnect: Bool) {
        guard let device = activeDevice else { return }
        tearDownSocket(resetReconnect: false)

        connectionGeneration &+= 1
        let generation = connectionGeneration
        isRegistered = false
        consecutivePingFailures = 0

        let port = useSecurePort ? 3001 : 3000
        let scheme = useSecurePort ? "wss" : "ws"
        guard let url = URL(string: "\(scheme)://\(device.ipAddress):\(port)") else {
            emit(.statusChanged(.disconnected))
            return
        }

        if isReconnect {
            emit(.statusChanged(.reconnecting(attempt: reconnectAttempt)))
        } else {
            emit(.statusChanged(.connecting))
        }

        let delegate = LocalTVTLSSessionDelegate(
            allowedHost: device.ipAddress,
            allowedPorts: [3001],
            onOpen: { [weak self] in
                Task {
                    await self?.handleSocketOpened(generation: generation)
                }
            },
            onClose: { [weak self] _, _ in
                Task {
                    await self?.handleSocketClosed(generation: generation)
                }
            }
        )

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 300
        config.timeoutIntervalForResource = 0
        config.waitsForConnectivity = false

        let newSession = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        let task = newSession.webSocketTask(with: url)
        task.maximumMessageSize = 4_194_304

        self.session = newSession
        self.socketTask = task

        task.resume()

        receiveTask = Task { [weak self] in
            await self?.runReceiveLoop(task: task, generation: generation)
        }
    }

    private func handleSocketOpened(generation: UInt64) {
        guard generation == connectionGeneration else { return }
        lastActivityAt = .now
        if savedClientKey == nil {
            emit(.statusChanged(.awaitingApproval))
        }
        sendRegisterHandshake(generation: generation)
        startPingLoop(generation: generation)
    }

    private func sendRegisterHandshake(generation: UInt64) {
        guard generation == connectionGeneration, let task = socketTask else { return }

        let permissions = [
            "LAUNCH",
            "LAUNCH_WEBAPP",
            "APP_TO_APP",
            "CLOSE",
            "TEST_OPEN",
            "TEST_PROTECTED",
            "CONTROL_AUDIO",
            "CONTROL_DISPLAY",
            "CONTROL_INPUT_JOYSTICK",
            "CONTROL_INPUT_MEDIA_RECORDING",
            "CONTROL_INPUT_MEDIA_PLAYBACK",
            "CONTROL_INPUT_TV",
            "CONTROL_POWER",
            "READ_APP_STATUS",
            "READ_CURRENT_CHANNEL",
            "READ_INPUT_DEVICE_LIST",
            "READ_NETWORK_STATE",
            "READ_RUNNING_APPS",
            "READ_TV_CHANNEL_LIST",
            "WRITE_NOTIFICATION_TOAST",
            "READ_POWER_STATE",
            "READ_COUNTRY_INFO",
            "CONTROL_INPUT_TEXT",
            "CONTROL_MOUSE_AND_KEYBOARD",
            "READ_INSTALLED_APPS"
        ]

        var payload: [String: Any] = [
            "forcePairing": false,
            "pairingType": "PROMPT",
            "manifest": [
                "manifestVersion": 1,
                "appVersion": "1.1",
                "signed": [
                    "created": "20140509",
                    "appId": "com.lge.test",
                    "vendorId": "com.lge",
                    "localizedAppNames": [
                        "": "TV Remote",
                        "ru-RU": "TV Remote"
                    ],
                    "localizedVendorNames": [
                        "": "TV Remote"
                    ],
                    "permissions": permissions,
                    "serial": "2f930e2d2cfe083771f68e4fe7bb07"
                ],
                "permissions": permissions
            ]
        ]

        if let savedClientKey, !savedClientKey.isEmpty {
            payload["client-key"] = savedClientKey
        }

        let envelope: [String: Any] = [
            "type": "register",
            "id": "register_0",
            "payload": payload
        ]

        guard let data = try? JSONSerialization.data(withJSONObject: envelope),
              let jsonText = String(data: data, encoding: .utf8) else {
            return
        }

        Task {
            try? await task.send(.string(jsonText))
        }
    }

    private func handleSocketClosed(generation: UInt64) {
        guard generation == connectionGeneration else { return }
        let wasNeverRegistered = !isRegistered
        isRegistered = false
        tearDownSocket(resetReconnect: false)

        if wasNeverRegistered && useSecurePort {
            // Many LG webOS TVs only accept plain ws:// on port 3000.
            useSecurePort = false
            openSocket(isReconnect: false)
            return
        }

        scheduleReconnectIfNeeded()
    }

    private func runReceiveLoop(task: URLSessionWebSocketTask, generation: UInt64) async {
        while !Task.isCancelled {
            do {
                let message = try await task.receive()
                guard generation == connectionGeneration else { return }
                lastActivityAt = .now
                consecutivePingFailures = 0

                let text: String
                switch message {
                case .string(let str):
                    text = str
                case .data(let data):
                    text = String(decoding: data, as: UTF8.self)
                @unknown default:
                    continue
                }
                handleIncomingMessage(text, generation: generation)
            } catch {
                guard generation == connectionGeneration else { return }
                let wasNeverRegistered = !isRegistered
                isRegistered = false
                tearDownSocket(resetReconnect: false)

                if wasNeverRegistered && useSecurePort {
                    useSecurePort = false
                    openSocket(isReconnect: false)
                    return
                }

                scheduleReconnectIfNeeded()
                return
            }
        }
    }

    private func handleIncomingMessage(_ text: String, generation: UInt64) {
        guard generation == connectionGeneration,
              let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }

        let type = json["type"] as? String ?? ""
        let id = json["id"] as? String ?? ""

        if let continuation = pendingRequests.removeValue(forKey: id) {
            continuation.resume(returning: json)
        }

        switch type {
        case "registered":
            isRegistered = true
            reconnectAttempt = 0
            if let payload = json["payload"] as? [String: Any],
               let clientKey = payload["client-key"] as? String,
               !clientKey.isEmpty,
               let deviceID = activeDevice?.id {
                savedClientKey = clientKey
                emit(.tokenReceived(deviceID: deviceID, token: clientKey))
            }
            emit(.statusChanged(.connected))

            Task { [weak self] in
                await self?.connectPointerInputSocket()
                await self?.requestInstalledApps()
            }

        case "response":
            if id == "register_0",
               let payload = json["payload"] as? [String: Any],
               (payload["pairingType"] as? String) == "PROMPT" {
                emit(.statusChanged(.awaitingApproval))
            }

        case "error":
            if id == "register_0" {
                isRegistered = false
                shouldAutoReconnect = false
                emit(.statusChanged(.unauthorized))
            }

        default:
            break
        }
    }

    // MARK: - Pointer Input Socket (Navigation Buttons)

    private func connectPointerInputSocket() async {
        guard isRegistered,
              let device = activeDevice,
              let response = await sendSSAPRequest(uri: "ssap://com.webos.service.networkinput/getPointerInputSocket", timeout: 3.0),
              let payload = response["payload"] as? [String: Any],
              let socketPath = payload["socketPath"] as? String,
              let url = URL(string: socketPath) else {
            return
        }

        pointerTask?.cancel(with: .normalClosure, reason: nil)
        pointerSession?.invalidateAndCancel()

        let delegate = LocalTVTLSSessionDelegate(allowedHost: device.ipAddress, allowedPorts: [3001])
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 300
        config.timeoutIntervalForResource = 0

        let pSession = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        let pTask = pSession.webSocketTask(with: url)
        pTask.resume()

        self.pointerSession = pSession
        self.pointerTask = pTask
    }

    private func sendPointerButton(_ buttonName: String) async -> Bool {
        if pointerTask == nil {
            await connectPointerInputSocket()
        }
        guard let pointerTask else { return false }

        let command = "type:button\nname:\(buttonName)\n\n"
        do {
            try await pointerTask.send(.string(command))
            lastActivityAt = .now
            return true
        } catch {
            self.pointerTask = nil
            await connectPointerInputSocket()
            if let retryTask = self.pointerTask {
                do {
                    try await retryTask.send(.string(command))
                    return true
                } catch {
                    return false
                }
            }
            return false
        }
    }

    // MARK: - SSAP Request Helper

    private func sendSSAPRequest(
        uri: String,
        payload: [String: Any]? = nil,
        timeout: Double = 2.8
    ) async -> [String: Any]? {
        guard let task = socketTask else { return nil }

        let reqId = "req_\(nextRequestNumber)"
        nextRequestNumber += 1

        var envelope: [String: Any] = [
            "id": reqId,
            "type": "request",
            "uri": uri
        ]
        if let payload {
            envelope["payload"] = payload
        }

        guard let data = try? JSONSerialization.data(withJSONObject: envelope),
              let jsonText = String(data: data, encoding: .utf8) else {
            return nil
        }

        return await withTaskGroup(of: [String: Any]?.self) { group in
            group.addTask { [weak self] in
                await withCheckedContinuation { continuation in
                    Task {
                        await self?.registerPendingRequest(id: reqId, continuation: continuation, task: task, text: jsonText)
                    }
                }
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(timeout))
                return nil
            }

            let first = await group.next() ?? nil
            group.cancelAll()
            pendingRequests.removeValue(forKey: reqId)?.resume(returning: [:])
            return first
        }
    }

    private func registerPendingRequest(
        id: String,
        continuation: CheckedContinuation<[String: Any], Never>,
        task: URLSessionWebSocketTask,
        text: String
    ) {
        pendingRequests[id] = continuation
        Task {
            do {
                try await task.send(.string(text))
                lastActivityAt = .now
            } catch {
                if let cont = pendingRequests.removeValue(forKey: id) {
                    cont.resume(returning: [:])
                }
            }
        }
    }

    // MARK: - Keepalive & Path Monitor

    private func startPingLoop(generation: UInt64) {
        pingTask?.cancel()
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(25))
                guard !Task.isCancelled, let self else { return }
                await self.performKeepaliveTick(generation: generation)
            }
        }
    }

    private func performKeepaliveTick(generation: UInt64) async {
        guard generation == connectionGeneration, isRegistered else { return }
        if ContinuousClock.now - lastActivityAt < .seconds(18) { return }

        let alive = await sendPingWithTimeout(seconds: 5.0)
        guard generation == connectionGeneration else { return }

        if alive {
            consecutivePingFailures = 0
            lastActivityAt = .now
        } else {
            consecutivePingFailures += 1
            if consecutivePingFailures >= 2 {
                isRegistered = false
                tearDownSocket(resetReconnect: false)
                scheduleReconnectIfNeeded()
            }
        }
    }

    private func sendPingWithTimeout(seconds: Double) async -> Bool {
        guard let task = socketTask else { return false }
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await withCheckedContinuation { continuation in
                    task.sendPing { error in
                        continuation.resume(returning: error == nil)
                    }
                }
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(seconds))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    private func startPathMonitorIfNeeded() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
        monitor.pathUpdateHandler = { [weak self] path in
            let ok = path.status == .satisfied
            Task {
                await self?.handleWiFiUpdate(isSatisfied: ok)
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.samsungremote.lg.wifi", qos: .utility))
        self.pathMonitor = monitor
    }

    private func stopPathMonitor() {
        pathMonitor?.cancel()
        pathMonitor = nil
    }

    private func handleWiFiUpdate(isSatisfied: Bool) {
        guard shouldAutoReconnect, activeDevice != nil else { return }
        if isSatisfied && !isRegistered && socketTask == nil {
            reconnectTask?.cancel()
            reconnectAttempt = 0
            openSocket(isReconnect: false)
        }
    }

    private func scheduleReconnectIfNeeded() {
        guard shouldAutoReconnect, activeDevice != nil else {
            emit(.statusChanged(.disconnected))
            return
        }

        reconnectTask?.cancel()
        reconnectAttempt += 1

        let delay: Double = reconnectAttempt == 1
            ? 0.6
            : min(1.2 * pow(1.8, Double(min(reconnectAttempt - 2, 4))), 15.0)
        let attempt = reconnectAttempt

        emit(.statusChanged(.reconnecting(attempt: attempt)))

        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            await self.openSocket(isReconnect: true)
        }
    }

    private func tearDownSocket(resetReconnect: Bool) {
        receiveTask?.cancel()
        receiveTask = nil
        pingTask?.cancel()
        pingTask = nil
        if resetReconnect {
            reconnectTask?.cancel()
            reconnectTask = nil
        }

        let continuations = pendingRequests.values
        pendingRequests.removeAll()
        for cont in continuations {
            cont.resume(returning: [:])
        }

        pointerTask?.cancel(with: .normalClosure, reason: nil)
        pointerTask = nil
        pointerSession?.invalidateAndCancel()
        pointerSession = nil

        socketTask?.cancel(with: .normalClosure, reason: nil)
        socketTask = nil
        session?.invalidateAndCancel()
        session = nil
        isRegistered = false
    }

    private func emit(_ event: WebSocketClientEvent) {
        onEvent(event)
    }
}
