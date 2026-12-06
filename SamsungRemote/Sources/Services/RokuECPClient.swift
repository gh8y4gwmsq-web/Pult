import Foundation

actor RokuECPClient {
    private let onEvent: @Sendable (WebSocketClientEvent) -> Void
    private let session: URLSession

    private var activeDevice: TVDevice?
    private var isOnline: Bool = false
    private var monitorTask: Task<Void, Never>?

    init(onEvent: @escaping @Sendable (WebSocketClientEvent) -> Void) {
        self.onEvent = onEvent
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 3.0
        config.timeoutIntervalForResource = 4.0
        self.session = URLSession(configuration: config)
    }

    func connect(to device: TVDevice) {
        monitorTask?.cancel()
        activeDevice = device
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
        let ok = await pingDevice(device)
        if ok {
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
        guard let device = activeDevice else { return false }
        let rokuKey: String = switch key {
        case .power: isOnline ? "PowerOff" : "PowerOn"
        case .home: "Home"
        case .back, .exit: "Back"
        case .source: "InputHDMI1"
        case .menu, .info, .guide: "Info"
        case .up: "Up"
        case .down: "Down"
        case .left: "Left"
        case .right: "Right"
        case .enter: "Select"
        case .volumeUp: "VolumeUp"
        case .volumeDown: "VolumeDown"
        case .mute: "VolumeMute"
        case .channelUp: "ChannelUp"
        case .channelDown: "ChannelDown"
        case .channelList: "InputTuner"
        case .play, .pause, .playBack, .stop: "Play"
        case .rewind: "Rev"
        case .fastForward: "Fwd"
        }

        let port = device.port ?? 8060
        guard let url = URL(string: "http://\(device.ipAddress):\(port)/keypress/\(rokuKey)") else {
            return false
        }
        return await postEmpty(url: url)
    }

    func sendInputString(_ text: String, finishInput: Bool = false) async -> Bool {
        guard let device = activeDevice else { return false }
        let port = device.port ?? 8060

        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?&=#+")

        for scalar in text.unicodeScalars {
            let charStr = String(scalar)
            guard let encoded = charStr.addingPercentEncoding(withAllowedCharacters: allowed),
                  let url = URL(string: "http://\(device.ipAddress):\(port)/keypress/Lit_\(encoded)") else {
                continue
            }
            _ = await postEmpty(url: url)
        }

        if finishInput {
            return await sendInputEnd()
        }
        return true
    }

    func sendInputEnd() async -> Bool {
        guard let device = activeDevice else { return false }
        let port = device.port ?? 8060
        guard let url = URL(string: "http://\(device.ipAddress):\(port)/keypress/Enter") else {
            return false
        }
        return await postEmpty(url: url)
    }

    func requestInstalledApps() async {
        guard let device = activeDevice else { return }
        let port = device.port ?? 8060
        guard let url = URL(string: "http://\(device.ipAddress):\(port)/query/apps") else { return }

        do {
            let (data, response) = try await session.data(from: url)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return }
            let apps = RokuAppsXMLParser.parse(data: data)
            if !apps.isEmpty {
                emit(.installedAppsLoaded(apps))
            }
        } catch {
            return
        }
    }

    func launchApp(appId: String) async -> AppLaunchResult {
        guard let device = activeDevice else { return .failed("Roku TV не выбран") }
        let port = device.port ?? 8060
        guard let encoded = appId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "http://\(device.ipAddress):\(port)/launch/\(encoded)") else {
            return .failed("Неверный App ID")
        }
        let ok = await postEmpty(url: url)
        return ok ? .confirmed : .failed("Roku вернул ошибку запуска")
    }

    // MARK: - Internal Helpers

    private func runConnectAndHealthLoop(device: TVDevice) async {
        var attempt = 0
        while !Task.isCancelled {
            let reachable = await pingDevice(device)
            if Task.isCancelled { return }

            if reachable {
                if !isOnline {
                    isOnline = true
                    attempt = 0
                    emit(.statusChanged(.connected))
                    await requestInstalledApps()
                }
                try? await Task.sleep(for: .seconds(22))
            } else {
                isOnline = false
                attempt += 1
                emit(.statusChanged(.reconnecting(attempt: attempt)))
                let delay = min(1.5 * Double(attempt), 12.0)
                try? await Task.sleep(for: .seconds(delay))
            }
        }
    }

    private func pingDevice(_ device: TVDevice) async -> Bool {
        let port = device.port ?? 8060
        guard let url = URL(string: "http://\(device.ipAddress):\(port)/query/device-info") else {
            return false
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 2.5
        do {
            let (_, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return false }
            return (200..<300).contains(http.statusCode)
        } catch {
            return false
        }
    }

    private func postEmpty(url: URL) async -> Bool {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 2.5
        request.setValue("0", forHTTPHeaderField: "Content-Length")
        do {
            let (_, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return false }
            return (200..<300).contains(http.statusCode)
        } catch {
            return false
        }
    }

    private func emit(_ event: WebSocketClientEvent) {
        onEvent(event)
    }
}

private final class RokuAppsXMLParser: NSObject, XMLParserDelegate {
    private var apps: [InstalledTVApp] = []
    private var currentId: String?
    private var currentName: String = ""

    static func parse(data: Data) -> [InstalledTVApp] {
        let parserDelegate = RokuAppsXMLParser()
        let parser = XMLParser(data: data)
        parser.delegate = parserDelegate
        parser.parse()
        return parserDelegate.apps.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        if elementName == "app", let id = attributeDict["id"], !id.isEmpty {
            currentId = id
            currentName = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if currentId != nil {
            currentName.append(string)
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        if elementName == "app", let id = currentId {
            let cleanName = currentName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanName.isEmpty {
                apps.append(InstalledTVApp(appId: id, name: cleanName, appType: 4))
            }
            currentId = nil
            currentName = ""
        }
    }
}
