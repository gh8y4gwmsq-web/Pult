import Foundation

actor PhilipsJointSpaceClient {
    private let onEvent: @Sendable (WebSocketClientEvent) -> Void

    private var activeDevice: TVDevice?
    private var baseURLString: String?
    private var session: URLSession?
    private var isOnline: Bool = false
    private var monitorTask: Task<Void, Never>?

    init(onEvent: @escaping @Sendable (WebSocketClientEvent) -> Void) {
        self.onEvent = onEvent
    }

    func connect(to device: TVDevice) {
        monitorTask?.cancel()
        session?.invalidateAndCancel()
        activeDevice = device
        baseURLString = nil
        isOnline = false

        let delegate = LocalTVTLSSessionDelegate(allowedHost: device.ipAddress, allowedPorts: [1926])
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 3.5
        config.timeoutIntervalForResource = 4.5
        self.session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)

        emit(.statusChanged(.connecting))
        monitorTask = Task { [weak self] in
            await self?.runConnectAndHealthLoop(device: device)
        }
    }

    func disconnect() {
        monitorTask?.cancel()
        monitorTask = nil
        session?.invalidateAndCancel()
        session = nil
        activeDevice = nil
        baseURLString = nil
        isOnline = false
        emit(.statusChanged(.disconnected))
    }

    func ensureConnected() async {
        guard let device = activeDevice else { return }
        if await resolveAndPing(device) {
            if !isOnline {
                isOnline = true
                emit(.statusChanged(.connected))
                await requestInstalledApps()
            }
        } else {
            connect(to: device)
        }
    }

    func sendKey(_ key: RemoteKey) async -> Bool {
        guard let baseURLString, let session else { return false }

        let philipsKey: String = switch key {
        case .power: "Standby"
        case .home: "Home"
        case .back: "Back"
        case .exit: "Exit"
        case .source: "Source"
        case .menu: "Options"
        case .info: "Info"
        case .guide, .channelList: "Guide"
        case .up: "CursorUp"
        case .down: "CursorDown"
        case .left: "CursorLeft"
        case .right: "CursorRight"
        case .enter: "Confirm"
        case .volumeUp: "VolumeUp"
        case .volumeDown: "VolumeDown"
        case .mute: "Mute"
        case .channelUp: "ChannelStepUp"
        case .channelDown: "ChannelStepDown"
        case .play, .playBack: "Play"
        case .pause: "Pause"
        case .stop: "Stop"
        case .rewind: "Rewind"
        case .fastForward: "FastForward"
        }

        guard let url = URL(string: "\(baseURLString)/6/input/key") else { return false }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["key": philipsKey])

        do {
            let (_, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return false }
            return (200..<300).contains(http.statusCode)
        } catch {
            return false
        }
    }

    func requestInstalledApps() async {
        guard let baseURLString, let session,
              let url = URL(string: "\(baseURLString)/6/applications") else { return }

        do {
            let (data, response) = try await session.data(from: url)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rawApps = json["applications"] as? [[String: Any]] else {
                return
            }

            let apps: [InstalledTVApp] = rawApps.compactMap { item in
                guard let id = item["id"] as? String, !id.isEmpty,
                      let label = item["label"] as? String, !label.isEmpty else {
                    return nil
                }
                var intentJSON: String?
                if let intent = item["intent"] as? [String: Any],
                   let intentData = try? JSONSerialization.data(withJSONObject: ["intent": intent]) {
                    intentJSON = String(data: intentData, encoding: .utf8)
                }
                return InstalledTVApp(appId: id, name: label, appType: 4, extraPayload: intentJSON)
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

            if !apps.isEmpty {
                emit(.installedAppsLoaded(apps))
            }
        } catch {
            return
        }
    }

    func launchApp(intentPayloadJSON: String) async -> AppLaunchResult {
        guard let baseURLString, let session,
              let url = URL(string: "\(baseURLString)/6/activities/launch"),
              let bodyData = intentPayloadJSON.data(using: .utf8) else {
            return .failed("Philips TV не готов к запуску")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = bodyData

        do {
            let (_, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return .failed(nil) }
            return (200..<300).contains(http.statusCode) ? .confirmed : .failed("Код \(http.statusCode)")
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    // MARK: - Internal Helpers

    private func runConnectAndHealthLoop(device: TVDevice) async {
        var attempt = 0
        while !Task.isCancelled {
            let ok = await resolveAndPing(device)
            if Task.isCancelled { return }

            if ok {
                if !isOnline {
                    isOnline = true
                    attempt = 0
                    emit(.statusChanged(.connected))
                    await requestInstalledApps()
                }
                try? await Task.sleep(for: .seconds(25))
            } else {
                isOnline = false
                attempt += 1
                emit(.statusChanged(.reconnecting(attempt: attempt)))
                try? await Task.sleep(for: .seconds(min(1.5 * Double(attempt), 12.0)))
            }
        }
    }

    private func resolveAndPing(_ device: TVDevice) async -> Bool {
        guard let session else { return false }

        let candidates: [String]
        if let baseURLString {
            candidates = [baseURLString]
        } else if device.port == 1926 {
            candidates = ["https://\(device.ipAddress):1926", "http://\(device.ipAddress):1925"]
        } else {
            candidates = ["http://\(device.ipAddress):1925", "https://\(device.ipAddress):1926"]
        }

        for base in candidates {
            guard let url = URL(string: "\(base)/6/system") else { continue }
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.timeoutInterval = 2.5
            if let (_, response) = try? await session.data(for: request),
               let http = response as? HTTPURLResponse,
               (200..<300).contains(http.statusCode) {
                baseURLString = base
                return true
            }
        }
        return false
    }

    private func emit(_ event: WebSocketClientEvent) {
        onEvent(event)
    }
}
