import Foundation

actor SonyBraviaClient {
    private let onEvent: @Sendable (WebSocketClientEvent) -> Void
    private let session: URLSession

    private var activeDevice: TVDevice?
    private var psk: String?
    private var authCookie: String?
    private var irccMap: [String: String] = [:]
    private var isOnline: Bool = false
    private var monitorTask: Task<Void, Never>?

    init(onEvent: @escaping @Sendable (WebSocketClientEvent) -> Void) {
        self.onEvent = onEvent
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 4.0
        config.timeoutIntervalForResource = 5.0
        config.httpCookieAcceptPolicy = .always
        self.session = URLSession(configuration: config)
    }

    func connect(to device: TVDevice, storedAuthCookie: String?) {
        monitorTask?.cancel()
        activeDevice = device
        psk = device.psk?.trimmingCharacters(in: .whitespacesAndNewlines)
        authCookie = storedAuthCookie
        isOnline = false
        emit(.statusChanged(.connecting))

        monitorTask = Task { [weak self] in
            await self?.runConnectAndHealthLoop(device: device)
        }
    }

    func disconnect() {
        monitorTask?.cancel()
        monitorTask = nil
        activeDevice = nil
        isOnline = false
        emit(.statusChanged(.disconnected))
    }

    func ensureConnected() async {
        guard let device = activeDevice else { return }
        let ok = await probeSystem(device)
        if ok {
            if !isOnline {
                isOnline = true
                emit(.statusChanged(.connected))
                await loadIRCCCodes(device)
                await requestInstalledApps()
            }
        } else {
            connect(to: device, storedAuthCookie: authCookie)
        }
    }

    func submitPairingPIN(_ pin: String) async -> Bool {
        guard let device = activeDevice else { return false }
        let cleanPin = pin.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanPin.isEmpty else { return false }

        let result = await performActRegister(device: device, pin: cleanPin)
        if result == .authenticated {
            isOnline = true
            emit(.statusChanged(.connected))
            await loadIRCCCodes(device)
            await requestInstalledApps()
            return true
        }
        emit(.messageError("Неверный PIN-код Sony Bravia. Попробуйте снова."))
        return false
    }

    func sendKey(_ key: RemoteKey) async -> Bool {
        guard let device = activeDevice else { return false }

        let code = resolveIRCCCode(for: key)
        guard let url = URL(string: "http://\(device.ipAddress)/sony/IRCC") else { return false }

        let soapBody = """
        <?xml version="1.0"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
          <s:Body>
            <u:X_SendIRCC xmlns:u="urn:schemas-sony-com:service:IRCC:1">
              <IRCCCode>\(code)</IRCCCode>
            </u:X_SendIRCC>
          </s:Body>
        </s:Envelope>
        """

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 3.0
        request.httpBody = Data(soapBody.utf8)
        request.setValue("text/xml; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        request.setValue("\"urn:schemas-sony-com:service:IRCC:1#X_SendIRCC\"", forHTTPHeaderField: "SOAPACTION")
        applyAuthHeaders(to: &request)

        do {
            let (_, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return false }
            return (200..<300).contains(http.statusCode)
        } catch {
            return false
        }
    }

    func requestInstalledApps() async {
        guard let device = activeDevice else { return }
        guard let data = await postJSONRPC(
            device: device,
            path: "/sony/appControl",
            method: "getApplicationList",
            paramsData: Data("[]".utf8)
        ),
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let result = json["result"] as? [[[String: Any]]],
        let items = result.first else {
            return
        }

        let apps: [InstalledTVApp] = items.compactMap { item in
            guard let title = item["title"] as? String, !title.isEmpty,
                  let uri = item["uri"] as? String, !uri.isEmpty else {
                return nil
            }
            return InstalledTVApp(appId: uri, name: title, appType: 4)
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

        if !apps.isEmpty {
            emit(.installedAppsLoaded(apps))
        }
    }

    func launchApp(uri: String) async -> AppLaunchResult {
        guard let device = activeDevice else { return .failed("Sony TV не выбран") }
        let paramsData = try? JSONSerialization.data(withJSONObject: [["uri": uri]])
        guard let data = await postJSONRPC(
            device: device,
            path: "/sony/appControl",
            method: "setActiveApp",
            paramsData: paramsData
        ),
        let result = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .failed("Нет ответа от Sony Bravia")
        }

        if result["error"] != nil {
            return .failed("Ошибка запуска Sony Bravia")
        }
        return .confirmed
    }

    // MARK: - Connection & Pairing

    private func runConnectAndHealthLoop(device: TVDevice) async {
        // First check whether auth is required
        let authProbe = await performActRegisterProbeIfNeeded(device: device)
        if authProbe == .pinRequired {
            emit(.statusChanged(.awaitingApproval))
            emit(.pinPairingRequired(deviceID: device.id))
            return
        }

        var attempt = 0
        while !Task.isCancelled {
            let reachable = await probeSystem(device)
            if Task.isCancelled { return }

            if reachable {
                if !isOnline {
                    isOnline = true
                    attempt = 0
                    emit(.statusChanged(.connected))
                    await loadIRCCCodes(device)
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

    private enum PairingResult {
        case authenticated
        case pinRequired
        case failed
    }

    private func performActRegisterProbeIfNeeded(device: TVDevice) async -> PairingResult {
        if let data = await postJSONRPC(device: device, path: "/sony/appControl", method: "getApplicationList"),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           json["result"] != nil {
            return .authenticated
        }
        if let psk, !psk.isEmpty {
            return .authenticated
        }
        return await performActRegister(device: device, pin: nil)
    }

    private func performActRegister(device: TVDevice, pin: String?) async -> PairingResult {
        guard let url = URL(string: "http://\(device.ipAddress)/sony/accessControl") else {
            return .failed
        }

        let clientUUID = device.id.uuidString
        let body: [String: Any] = [
            "id": 1,
            "method": "actRegister",
            "version": "1.0",
            "params": [
                [
                    "clientid": "SamsungRemoteiOS:\(clientUUID)",
                    "nickname": "TV Remote (iPhone)",
                    "level": "private"
                ],
                [
                    [
                        "value": "yes",
                        "function": "WOL"
                    ]
                ]
            ]
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 4.0
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        if let pin {
            let creds = Data(":\(pin)".utf8).base64EncodedString()
            request.setValue("Basic \(creds)", forHTTPHeaderField: "Authorization")
        }

        do {
            let (_, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return .failed }

            if (200..<300).contains(http.statusCode) {
                if let setCookie = http.value(forHTTPHeaderField: "Set-Cookie") {
                    let token = setCookie.components(separatedBy: ";").first ?? setCookie
                    authCookie = token
                    emit(.tokenReceived(deviceID: device.id, token: token))
                }
                return .authenticated
            } else if http.statusCode == 401 {
                return .pinRequired
            }
            return .failed
        } catch {
            return .failed
        }
    }

    private func probeSystem(_ device: TVDevice) async -> Bool {
        let res = await postJSONRPC(
            device: device,
            path: "/sony/system",
            method: "getSystemInformation"
        )
        return res != nil
    }

    private func loadIRCCCodes(_ device: TVDevice) async {
        guard let data = await postJSONRPC(
            device: device,
            path: "/sony/system",
            method: "getRemoteControllerInfo"
        ),
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let result = json["result"] as? [Any],
        result.count > 1,
        let commands = result[1] as? [[String: Any]] else {
            return
        }

        var map: [String: String] = [:]
        for item in commands {
            if let name = item["name"] as? String,
               let value = item["value"] as? String {
                map[name] = value
            }
        }
        if !map.isEmpty {
            irccMap = map
        }
    }

    private func postJSONRPC(
        device: TVDevice,
        path: String,
        method: String,
        paramsData: Data? = nil
    ) async -> Data? {
        guard let url = URL(string: "http://\(device.ipAddress)\(path)") else { return nil }
        let paramsObj = paramsData.flatMap { try? JSONSerialization.jsonObject(with: $0) } ?? []
        let payload: [String: Any] = [
            "method": method,
            "id": 1,
            "params": paramsObj,
            "version": "1.0"
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 3.5
        request.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeaders(to: &request)

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return nil
            }
            return data
        } catch {
            return nil
        }
    }

    private func applyAuthHeaders(to request: inout URLRequest) {
        if let psk, !psk.isEmpty {
            request.setValue(psk, forHTTPHeaderField: "X-Auth-PSK")
        }
        if let authCookie, !authCookie.isEmpty {
            request.setValue(authCookie, forHTTPHeaderField: "Cookie")
        }
    }

    private func resolveIRCCCode(for key: RemoteKey) -> String {
        let lookupNames: [String] = switch key {
        case .power: ["PowerOff", "TvPower"]
        case .home: ["Home"]
        case .back: ["Return"]
        case .exit: ["Exit"]
        case .source: ["Input"]
        case .menu: ["Options", "ActionMenu"]
        case .info: ["Display", "Info"]
        case .guide: ["GGuide", "Guide"]
        case .up: ["Up"]
        case .down: ["Down"]
        case .left: ["Left"]
        case .right: ["Right"]
        case .enter: ["Confirm", "DpadCenter"]
        case .volumeUp: ["VolumeUp"]
        case .volumeDown: ["VolumeDown"]
        case .mute: ["Mute"]
        case .channelUp: ["ChannelUp"]
        case .channelDown: ["ChannelDown"]
        case .channelList: ["GGuide"]
        case .play, .playBack: ["Play"]
        case .pause: ["Pause"]
        case .stop: ["Stop"]
        case .rewind: ["Rewind"]
        case .fastForward: ["Forward"]
        }

        for name in lookupNames {
            if let dynamicCode = irccMap[name] {
                return dynamicCode
            }
        }

        // Standard Sony Bravia IRCC-IP fallback codes
        return switch key {
        case .power: "AAAAAQAAAAEAAAAvAw=="
        case .home: "AAAAAQAAAAEAAABgAw=="
        case .back: "AAAAAgAAAJcAAAAjAw=="
        case .exit: "AAAAAQAAAAEAAABjAw=="
        case .source: "AAAAAQAAAAEAAAAlAw=="
        case .menu: "AAAAAgAAAJcAAAA2Aw=="
        case .info: "AAAAAQAAAAEAAAA6Aw=="
        case .guide: "AAAAAgAAAKQAAABbAw=="
        case .up: "AAAAAQAAAAEAAAB0Aw=="
        case .down: "AAAAAQAAAAEAAAB1Aw=="
        case .left: "AAAAAQAAAAEAAAA0Aw=="
        case .right: "AAAAAQAAAAEAAAAzAw=="
        case .enter: "AAAAAQAAAAEAAABlAw=="
        case .volumeUp: "AAAAAQAAAAEAAAASAw=="
        case .volumeDown: "AAAAAQAAAAEAAAATAw=="
        case .mute: "AAAAAQAAAAEAAAAUAw=="
        case .channelUp: "AAAAAQAAAAEAAAAQAw=="
        case .channelDown: "AAAAAQAAAAEAAAARAw=="
        case .channelList: "AAAAAgAAAKQAAABbAw=="
        case .play, .playBack: "AAAAAgAAAJcAAAAaAw=="
        case .pause: "AAAAAgAAAJcAAAAZAw=="
        case .stop: "AAAAAgAAAJcAAAAYAw=="
        case .rewind: "AAAAAgAAAJcAAAAbAw=="
        case .fastForward: "AAAAAgAAAJcAAAAcAw=="
        }
    }

    private func emit(_ event: WebSocketClientEvent) {
        onEvent(event)
    }
}
