import Foundation

enum WebSocketClientEvent: Sendable {
    case statusChanged(ConnectionStatus)
    case tokenReceived(deviceID: UUID, token: String)
    case messageError(String)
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

private struct IncomingSocketEnvelope: Decodable, Sendable {
    struct Payload: Decodable, Sendable {
        let token: String?
        let id: String?
        let message: String?
    }

    let event: String?
    let data: Payload?

    enum CodingKeys: String, CodingKey {
        case event
        case data
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.event = try container.decodeIfPresent(String.self, forKey: .event)
        self.data = try? container.decodeIfPresent(Payload.self, forKey: .data)
    }
}

actor SamsungWebSocketClient {
    private static let appDisplayName = "SamsungRemote"
    private static let base64AppName = Data(appDisplayName.utf8).base64EncodedString()
    private static let tizenSecurePort = 8002
    private static let maxBackoffSeconds: Double = 30.0

    private let onEvent: @Sendable (WebSocketClientEvent) -> Void

    private var activeDevice: TVDevice?
    private var savedToken: String?
    private var session: URLSession?
    private var socketTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?

    private var connectionGeneration: UInt64 = 0
    private var reconnectAttempt: Int = 0
    private var shouldAutoReconnect: Bool = false
    private var isChannelConnected: Bool = false

    init(onEvent: @escaping @Sendable (WebSocketClientEvent) -> Void) {
        self.onEvent = onEvent
    }

    func connect(to device: TVDevice, token: String?) {
        tearDownSocket(resetReconnect: true)
        activeDevice = device
        savedToken = token
        shouldAutoReconnect = true
        reconnectAttempt = 0
        openSocket(isReconnect: false)
    }

    func disconnect(userInitiated: Bool = true) {
        if userInitiated {
            shouldAutoReconnect = false
            activeDevice = nil
            reconnectAttempt = 0
        }
        tearDownSocket(resetReconnect: true)
        emit(.statusChanged(.disconnected))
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

    func launchApp(appId: String, launchType: TizenApp.LaunchType) async -> Bool {
        let payload = AppLaunchEnvelope(
            method: "ms.channel.emit",
            params: AppLaunchParams(
                data: AppLaunchData(
                    actionType: launchType.rawValue,
                    appId: appId
                ),
                event: "ed.apps.launch",
                to: "host"
            )
        )
        return await sendJSON(payload)
    }

    // MARK: - Internal Connection Lifecycle

    private func openSocket(isReconnect: Bool) {
        guard let device = activeDevice else { return }
        tearDownSocket(resetReconnect: false)

        connectionGeneration &+= 1
        let generation = connectionGeneration
        isChannelConnected = false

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
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 0
        config.waitsForConnectivity = false

        let newSession = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        let task = newSession.webSocketTask(with: url)
        task.maximumMessageSize = 1_048_576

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
            if let newToken = envelope.data?.token,
               !newToken.isEmpty,
               let deviceID = activeDevice?.id {
                savedToken = newToken
                emit(.tokenReceived(deviceID: deviceID, token: newToken))
            }
            emit(.statusChanged(.connected))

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
            emit(.messageError("Время подтверждения на телевизоре истекло. Нажмите «Подключить» и выберите «Разрешить» на экране ТВ."))
            emit(.statusChanged(.disconnected))

        case "ms.error":
            if let message = envelope.data?.message, !message.isEmpty {
                emit(.messageError(message))
            }

        default:
            break
        }
    }

    private func startPingLoop(generation: UInt64) {
        pingTask?.cancel()
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(20))
                guard !Task.isCancelled, let self else { return }
                let alive = await self.sendPing(generation: generation)
                if !alive { return }
            }
        }
    }

    private func sendPing(generation: UInt64) async -> Bool {
        guard generation == connectionGeneration, let task = socketTask else {
            return false
        }
        return await withCheckedContinuation { continuation in
            task.sendPing { [weak self] error in
                if error != nil {
                    Task {
                        await self?.handlePingFailure(generation: generation)
                    }
                    continuation.resume(returning: false)
                } else {
                    continuation.resume(returning: true)
                }
            }
        }
    }

    private func handlePingFailure(generation: UInt64) {
        guard generation == connectionGeneration else { return }
        isChannelConnected = false
        tearDownSocket(resetReconnect: false)
        scheduleReconnectIfNeeded()
    }

    private func scheduleReconnectIfNeeded() {
        guard shouldAutoReconnect, activeDevice != nil else {
            emit(.statusChanged(.disconnected))
            return
        }

        reconnectTask?.cancel()
        reconnectAttempt += 1
        let exponent = Double(min(reconnectAttempt - 1, 5))
        let baseDelay = min(pow(2.0, exponent), Self.maxBackoffSeconds)
        let jitter = Double.random(in: 0.0...0.35)
        let delay = baseDelay + jitter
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

    enum CodingKeys: String, CodingKey {
        case actionType = "action_type"
        case appId
    }
}
