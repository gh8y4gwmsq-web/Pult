import Foundation
import Network

enum WebSocketClientEvent: Sendable {
    case statusChanged(ConnectionStatus)
    case tokenReceived(deviceID: UUID, token: String)
    case installedAppsLoaded([InstalledTVApp])
    case messageError(String)
}

enum AppLaunchResult: Sendable {
    case confirmed
    case sentNoAck
    case failed(String?)
}

/// Accepts Samsung Tizen TV's self-signed TLS certificate strictly on the configured local TV host and port 8002.
private final class LocalTVTLSSessionDelegate: NSObject, URLSessionDelegate, URLSessionWebSocketDelegate, Sendable {
    private let allowedHost: String
    private let allowedPort: Int
    private let onOpen: @Sendable () -> Void
    private let onClose: @Sendable (URLSessionWebSocketTask.CloseCode, String?) -> Void

    init(
        allowedHost: String,
        allowedPort: Int = 8002,
        onOpen: @escaping @Sendable () -> Void,
        onClose: @escaping @Sendable (URLSessionWebSocketTask.CloseCode, String?) -> Void
    ) {
        self.allowedHost = allowedHost
        self.allowedPort = allowedPort
        self.onOpen = onOpen
        self.onClose = onClose
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let space = challenge.protectionSpace
        if space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           space.host == allowedHost,
           space.port == allowedPort,
           let serverTrust = space.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: serverTrust))
            return
        }
        completionHandler(.performDefaultHandling, nil)
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol protocol: String?
    ) {
        onOpen()
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        let text = reason.flatMap { String(data: $0, encoding: .utf8) }
        onClose(closeCode, text)
    }
}

private struct RawInstalledAppItem: Decodable, Sendable {
    let appId: String?
    let name: String?
    let appTypeInt: Int?
    let appTypeString: String?
    let isRunning: Bool?

    enum CodingKeys: String, CodingKey {
        case appId
        case name
        case appType = "app_type"
        case running
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.appId = try? container.decodeIfPresent(String.self, forKey: .appId)
        self.name = try? container.decodeIfPresent(String.self, forKey: .name)
        self.appTypeInt = try? container.decodeIfPresent(Int.self, forKey: .appType)
        self.appTypeString = try? container.decodeIfPresent(String.self, forKey: .appType)
        self.isRunning = try? container.decodeIfPresent(Bool.self, forKey: .running)
    }

    func toModel() -> InstalledTVApp? {
        guard let appId, !appId.isEmpty, let name, !name.isEmpty else { return nil }
        let resolvedType: Int
        if let appTypeInt {
            resolvedType = appTypeInt
        } else if let appTypeString, let parsed = Int(appTypeString) {
            resolvedType = parsed
        } else {
            resolvedType = 2
        }
        return InstalledTVApp(
            appId: appId,
            name: name,
            appType: resolvedType,
            isRunning: isRunning ?? false
        )
    }
}

private struct IncomingSocketEnvelope: Decodable, Sendable {
    struct DataObject: Decodable, Sendable {
        let token: String?
        let id: String?
        let message: String?
        let status: Int?
        let result: Bool?
        let data: [RawInstalledAppItem]?

        enum CodingKeys: String, CodingKey {
            case token
            case id
            case message
            case status
            case result
            case data
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.token = try? container.decodeIfPresent(String.self, forKey: .token)
            self.id = try? container.decodeIfPresent(String.self, forKey: .id)
            self.message = try? container.decodeIfPresent(String.self, forKey: .message)
            self.status = try? container.decodeIfPresent(Int.self, forKey: .status)
            self.result = try? container.decodeIfPresent(Bool.self, forKey: .result)
            self.data = try? container.decodeIfPresent([RawInstalledAppItem].self, forKey: .data)
        }
    }

    let event: String?
    let dataObject: DataObject?
    let dataStatusCode: Int?
    let dataArray: [RawInstalledAppItem]?

    enum CodingKeys: String, CodingKey {
        case event
        case data
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.event = try container.decodeIfPresent(String.self, forKey: .event)
        self.dataObject = try? container.decodeIfPresent(DataObject.self, forKey: .data)
        self.dataStatusCode = try? container.decodeIfPresent(Int.self, forKey: .data)
        self.dataArray = try? container.decodeIfPresent([RawInstalledAppItem].self, forKey: .data)
    }
}

actor SamsungWebSocketClient {
    private static let appDisplayName = "SamsungRemote"
    private static let base64AppName = Data(appDisplayName.utf8).base64EncodedString()
    private static let tizenSecurePort = 8002
    private static let maxBackoffSeconds: Double = 15.0

    private let onEvent: @Sendable (WebSocketClientEvent) -> Void

    private var activeDevice: TVDevice?
    private var savedToken: String?
    private var session: URLSession?
    private var socketTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var pathMonitor: NWPathMonitor?

    private var connectionGeneration: UInt64 = 0
    private var reconnectAttempt: Int = 0
    private var consecutivePingFailures: Int = 0
    private var shouldAutoReconnect: Bool = false
    private var isChannelConnected: Bool = false
    private var lastActivityAt: ContinuousClock.Instant = .now

    private var pendingLaunchToken: UUID?
    private var pendingLaunchOutcome: AppLaunchResult?

    init(onEvent: @escaping @Sendable (WebSocketClientEvent) -> Void) {
        self.onEvent = onEvent
    }

    func connect(to device: TVDevice, token: String?) {
        tearDownSocket(resetReconnect: true)
        activeDevice = device
        if let token, !token.isEmpty {
            savedToken = token
        } else {
            savedToken = nil
        }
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

    /// Called when the app returns to foreground. Probes the live socket with a fast ping
    /// instead of tearing down an already healthy connection.
    func ensureConnected() async {
        guard let device = activeDevice, shouldAutoReconnect else { return }

        if isChannelConnected, socketTask != nil {
            let alive = await sendPingWithTimeout(seconds: 1.6)
            if alive {
                consecutivePingFailures = 0
                emit(.statusChanged(.connected))
                return
            }
        }

        // Socket died while suspended in background: immediately reconnect with zero backoff.
        reconnectAttempt = 0
        openSocket(isReconnect: false)
        _ = device
    }

    func sendKey(_ key: RemoteKey, command: RemoteKeyCommand = .click) async -> Bool {
        let payload = RemoteControlEnvelope(
            method: "ms.remote.control",
            params: RemoteKeyParams(
                cmd: command.rawValue,
                dataOfCmd: key.rawValue,
                option: "false",
                typeOfRemote: "SendRemoteKey"
            )
        )
        return await sendJSON(payload)
    }

    /// Direct UTF-8 text input via Tizen SendInputString (Base64 encoded).
    func sendInputString(_ text: String, finishInput: Bool = false) async -> Bool {
        let base64Text = Data(text.utf8).base64EncodedString()
        let payload = InputStringEnvelope(
            method: "ms.remote.control",
            params: InputStringParams(
                cmd: base64Text,
                dataOfCmd: "base64",
                typeOfRemote: "SendInputString"
            )
        )
        let ok = await sendJSON(payload)
        if ok && finishInput {
            try? await Task.sleep(for: .milliseconds(80))
            _ = await sendInputEnd()
        }
        return ok
    }

    func sendInputEnd() async -> Bool {
        let payload = InputEndEnvelope(
            method: "ms.remote.control",
            params: InputEndParams(typeOfRemote: "SendInputEnd")
        )
        return await sendJSON(payload)
    }

    func requestInstalledApps() async {
        let payload = InstalledAppsEnvelope(
            method: "ms.channel.emit",
            params: InstalledAppsParams(
                event: "ed.installedApp.get",
                to: "host"
            )
        )
        _ = await sendJSON(payload)
    }

    func launchApp(appId: String, launchType: TizenApp.LaunchType) async -> AppLaunchResult {
        let token = UUID()
        pendingLaunchToken = token
        pendingLaunchOutcome = nil

        let payload = AppLaunchEnvelope(
            method: "ms.channel.emit",
            params: AppLaunchParams(
                data: AppLaunchData(
                    actionType: launchType.rawValue,
                    appId: appId,
                    metaTag: ""
                ),
                event: "ed.apps.launch",
                to: "host"
            )
        )

        let wrote = await sendJSON(payload)
        guard wrote else {
            if pendingLaunchToken == token {
                pendingLaunchToken = nil
                pendingLaunchOutcome = nil
            }
            return .failed("Соединение с ТВ не активно")
        }

        // Wait briefly for an explicit ed.apps.launch or ms.error acknowledgement from Tizen.
        for _ in 0..<8 {
            try? await Task.sleep(for: .milliseconds(55))
            if pendingLaunchToken == token, let outcome = pendingLaunchOutcome {
                pendingLaunchToken = nil
                pendingLaunchOutcome = nil
                return outcome
            }
        }

        if pendingLaunchToken == token {
            pendingLaunchToken = nil
            pendingLaunchOutcome = nil
        }
        return .sentNoAck
    }

    // MARK: - Internal Connection Lifecycle

    private func openSocket(isReconnect: Bool) {
        guard let device = activeDevice else { return }
        tearDownSocket(resetReconnect: false)

        connectionGeneration &+= 1
        let generation = connectionGeneration
        isChannelConnected = false
        consecutivePingFailures = 0

        guard let url = buildWebSocketURL(ipAddress: device.ipAddress, token: savedToken) else {
            emit(.messageError("Неверный URL WebSocket для \(device.ipAddress)."))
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
            allowedPort: Self.tizenSecurePort,
            onOpen: { [weak self] in
                Task {
                    await self?.handleSocketOpened(generation: generation)
                }
            },
            onClose: { [weak self] closeCode, _ in
                Task {
                    await self?.handleSocketClosed(generation: generation, closeCode: closeCode)
                }
            }
        )

        let config = URLSessionConfiguration.ephemeral
        // Crucial: URLSessionWebSocketTask uses timeoutIntervalForRequest as an inactivity read timeout.
        // Setting 300s prevents iOS from dropping idle TV WebSocket connections every few seconds.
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

    private func buildWebSocketURL(ipAddress: String, token: String?) -> URL? {
        var components = URLComponents()
        components.scheme = "wss"
        components.host = ipAddress
        components.port = Self.tizenSecurePort
        components.path = "/api/v2/channels/samsung.remote.control"

        var queryItems = [
            URLQueryItem(name: "name", value: Self.base64AppName)
        ]
        if let token, !token.isEmpty {
            queryItems.append(URLQueryItem(name: "token", value: token))
        }
        components.queryItems = queryItems
        return components.url
    }

    private func handleSocketOpened(generation: UInt64) {
        guard generation == connectionGeneration else { return }
        lastActivityAt = .now
        if !isChannelConnected {
            if savedToken?.isEmpty ?? true {
                emit(.statusChanged(.awaitingApproval))
            } else {
                emit(.statusChanged(.connecting))
            }
        }
        startPingLoop(generation: generation)
    }

    private func handleSocketClosed(generation: UInt64, closeCode: URLSessionWebSocketTask.CloseCode) {
        guard generation == connectionGeneration else { return }
        let wasAuthorizedFailure = closeCode == .policyViolation
        isChannelConnected = false
        tearDownSocket(resetReconnect: false)
        if wasAuthorizedFailure {
            shouldAutoReconnect = false
            emit(.statusChanged(.unauthorized))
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

                switch message {
                case .string(let text):
                    handleIncomingText(text, generation: generation)
                case .data(let data):
                    let text = String(decoding: data, as: UTF8.self)
                    handleIncomingText(text, generation: generation)
                @unknown default:
                    break
                }
            } catch {
                guard generation == connectionGeneration else { return }
                isChannelConnected = false
                tearDownSocket(resetReconnect: false)
                scheduleReconnectIfNeeded()
                return
            }
        }
    }

    private func handleIncomingText(_ text: String, generation: UInt64) {
        guard generation == connectionGeneration,
              let data = text.data(using: .utf8),
              let envelope = try? JSONDecoder().decode(IncomingSocketEnvelope.self, from: data),
              let event = envelope.event else {
            return
        }

        switch event {
        case "ms.channel.connect":
            isChannelConnected = true
            reconnectAttempt = 0
            consecutivePingFailures = 0
            if let newToken = envelope.dataObject?.token,
               !newToken.isEmpty,
               let deviceID = activeDevice?.id {
                savedToken = newToken
                emit(.tokenReceived(deviceID: deviceID, token: newToken))
            }
            emit(.statusChanged(.connected))

            // Automatically fetch exact installed apps & appIds on the connected TV.
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(250))
                await self?.requestInstalledApps()
            }

        case "ed.installedApp.get":
            let rawItems = envelope.dataObject?.data ?? envelope.dataArray ?? []
            let apps = rawItems.compactMap { $0.toModel() }
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            if !apps.isEmpty {
                emit(.installedAppsLoaded(apps))
            }

        case "ed.apps.launch":
            if let status = envelope.dataObject?.status ?? envelope.dataStatusCode {
                if (200..<300).contains(status) {
                    pendingLaunchOutcome = .confirmed
                } else {
                    pendingLaunchOutcome = .failed("Код ответа ТВ: \(status)")
                }
            } else if let msg = envelope.dataObject?.message, !msg.isEmpty {
                pendingLaunchOutcome = .failed(msg)
            } else {
                pendingLaunchOutcome = .confirmed
            }

        case "ms.channel.unauthorized":
            isChannelConnected = false
            shouldAutoReconnect = false
            savedToken = nil
            tearDownSocket(resetReconnect: true)
            emit(.statusChanged(.unauthorized))

        case "ms.channel.timeOut":
            isChannelConnected = false
            shouldAutoReconnect = false
            tearDownSocket(resetReconnect: true)
            emit(.messageError("Время подтверждения на телевизоре истекло. Нажмите «Переподключить» и выберите «Разрешить» на экране ТВ."))
            emit(.statusChanged(.disconnected))

        case "ms.error":
            let message = envelope.dataObject?.message
            if pendingLaunchToken != nil {
                pendingLaunchOutcome = .failed(message)
            } else if let message, !message.isEmpty {
                emit(.messageError(message))
            }

        default:
            break
        }
    }

    // MARK: - Keepalive & Network Path Monitor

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
        guard generation == connectionGeneration, isChannelConnected else { return }

        // If traffic flowed in the last 18s, no ping needed right now.
        if ContinuousClock.now - lastActivityAt < .seconds(18) {
            return
        }

        let alive = await sendPingWithTimeout(seconds: 5.0)
        guard generation == connectionGeneration else { return }

        if alive {
            consecutivePingFailures = 0
            lastActivityAt = .now
        } else {
            consecutivePingFailures += 1
            // Require 2 consecutive ping failures before tearing down so transient Wi-Fi hiccups don't drop the session.
            if consecutivePingFailures >= 2 {
                isChannelConnected = false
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
            let isSatisfied = path.status == .satisfied
            Task {
                await self?.handleWiFiPathUpdate(isSatisfied: isSatisfied)
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.samsungremote.wifi.monitor", qos: .utility))
        self.pathMonitor = monitor
    }

    private func stopPathMonitor() {
        pathMonitor?.cancel()
        pathMonitor = nil
    }

    private func handleWiFiPathUpdate(isSatisfied: Bool) {
        guard shouldAutoReconnect, activeDevice != nil else { return }
        if isSatisfied && !isChannelConnected && socketTask == nil {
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

        // Fast first reconnect (0.6s), then smooth bounded backoff up to 15s.
        let delay: Double
        if reconnectAttempt == 1 {
            delay = 0.6
        } else {
            let exponent = Double(min(reconnectAttempt - 2, 4))
            delay = min(1.2 * pow(1.8, exponent), Self.maxBackoffSeconds)
        }
        let attempt = reconnectAttempt

        emit(.statusChanged(.reconnecting(attempt: attempt)))

        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            await self.openSocket(isReconnect: true)
        }
    }

    private func sendJSON<T: Encodable & Sendable>(_ value: T) async -> Bool {
        guard isChannelConnected, let task = socketTask else { return false }
        guard let data = try? JSONEncoder().encode(value),
              let jsonString = String(data: data, encoding: .utf8) else {
            return false
        }
        do {
            try await task.send(.string(jsonString))
            lastActivityAt = .now
            return true
        } catch {
            isChannelConnected = false
            tearDownSocket(resetReconnect: false)
            scheduleReconnectIfNeeded()
            return false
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
        socketTask?.cancel(with: .normalClosure, reason: nil)
        socketTask = nil
        session?.invalidateAndCancel()
        session = nil
        isChannelConnected = false
    }

    private func emit(_ event: WebSocketClientEvent) {
        onEvent(event)
    }
}

// MARK: - Outgoing JSON Envelopes

private struct RemoteControlEnvelope: Encodable, Sendable {
    let method: String
    let params: RemoteKeyParams
}

private struct RemoteKeyParams: Encodable, Sendable {
    let cmd: String
    let dataOfCmd: String
    let option: String
    let typeOfRemote: String

    enum CodingKeys: String, CodingKey {
        case cmd = "Cmd"
        case dataOfCmd = "DataOfCmd"
        case option = "Option"
        case typeOfRemote = "TypeOfRemote"
    }
}

private struct InputStringEnvelope: Encodable, Sendable {
    let method: String
    let params: InputStringParams
}

private struct InputStringParams: Encodable, Sendable {
    let cmd: String
    let dataOfCmd: String
    let typeOfRemote: String

    enum CodingKeys: String, CodingKey {
        case cmd = "Cmd"
        case dataOfCmd = "DataOfCmd"
        case typeOfRemote = "TypeOfRemote"
    }
}

private struct InputEndEnvelope: Encodable, Sendable {
    let method: String
    let params: InputEndParams
}

private struct InputEndParams: Encodable, Sendable {
    let typeOfRemote: String

    enum CodingKeys: String, CodingKey {
        case typeOfRemote = "TypeOfRemote"
    }
}

private struct InstalledAppsEnvelope: Encodable, Sendable {
    let method: String
    let params: InstalledAppsParams
}

private struct InstalledAppsParams: Encodable, Sendable {
    let event: String
    let to: String
}

private struct AppLaunchEnvelope: Encodable, Sendable {
    let method: String
    let params: AppLaunchParams
}

private struct AppLaunchParams: Encodable, Sendable {
    let data: AppLaunchData
    let event: String
    let to: String
}

private struct AppLaunchData: Encodable, Sendable {
    let actionType: String
    let appId: String
    let metaTag: String

    enum CodingKeys: String, CodingKey {
        case actionType = "action_type"
        case appId
        case metaTag
    }
}
