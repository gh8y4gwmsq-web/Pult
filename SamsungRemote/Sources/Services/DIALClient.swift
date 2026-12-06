import Foundation

actor DIALClient {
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
            await self?.runHealthLoop(device: device)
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
        if await probe(device) {
            if !isOnline {
                isOnline = true
                emit(.statusChanged(.connected))
            }
        } else {
            connect(to: device)
        }
    }

    /// Launches an app using UPnP DIAL (works across Android TV / Google TV :8008, Fire TV, Vizio, Panasonic, Samsung, LG, Sony).
    func launchApp(dialAppNames: [String], for device: TVDevice? = nil) async -> AppLaunchResult {
        guard let target = device ?? activeDevice else { return .failed("ТВ не выбран") }

        let baseCandidates = candidateBaseURLs(for: target)
        for base in baseCandidates {
            let normalizedBase = base.hasSuffix("/") ? base : base + "/"
            for appName in dialAppNames {
                guard let encoded = appName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
                      let url = URL(string: "\(normalizedBase)\(encoded)") else {
                    continue
                }

                var request = URLRequest(url: url)
                request.httpMethod = "POST"
                request.timeoutInterval = 3.0
                request.setValue("0", forHTTPHeaderField: "Content-Length")

                if let (_, response) = try? await session.data(for: request),
                   let http = response as? HTTPURLResponse,
                   (200..<300).contains(http.statusCode) {
                    return .confirmed
                }
            }
        }
        return .failed("DIAL не ответил на запуск приложения")
    }

    // MARK: - Helpers

    private func candidateBaseURLs(for device: TVDevice) -> [String] {
        var urls: [String] = []
        if let saved = device.dialApplicationURL, !saved.isEmpty {
            urls.append(saved)
        }
        let ip = device.ipAddress
        urls.append("http://\(ip):8008/apps/")
        urls.append("http://\(ip):8080/ws/apps/")
        urls.append("http://\(ip):8001/api/v2/applications/")
        urls.append("http://\(ip):56789/apps/")
        urls.append("http://\(ip):36277/apps/")
        return urls
    }

    private func runHealthLoop(device: TVDevice) async {
        var attempt = 0
        while !Task.isCancelled {
            let reachable = await probe(device)
            if Task.isCancelled { return }

            if reachable {
                if !isOnline {
                    isOnline = true
                    attempt = 0
                    emit(.statusChanged(.connected))
                    populateKnownDIALApps(for: device)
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

    private func probe(_ device: TVDevice) async -> Bool {
        for base in candidateBaseURLs(for: device) {
            let normalized = base.hasSuffix("/") ? base : base + "/"
            guard let url = URL(string: "\(normalized)YouTube") else { continue }
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.timeoutInterval = 2.0
            if let (_, response) = try? await session.data(for: request),
               let http = response as? HTTPURLResponse,
               (200..<500).contains(http.statusCode) {
                return true
            }
        }
        return false
    }

    private func populateKnownDIALApps(for device: TVDevice) {
        let base = (device.dialApplicationURL?.isEmpty == false)
            ? device.dialApplicationURL!
            : "http://\(device.ipAddress):8008/apps/"
        let normalized = base.hasSuffix("/") ? base : base + "/"

        Task {
            var available: [InstalledTVApp] = []
            for preset in TizenApp.defaults {
                for dialName in preset.dialAppNames {
                    guard let url = URL(string: "\(normalized)\(dialName)") else { continue }
                    var req = URLRequest(url: url)
                    req.httpMethod = "GET"
                    req.timeoutInterval = 1.5
                    if let (_, resp) = try? await session.data(for: req),
                       let http = resp as? HTTPURLResponse,
                       (200..<300).contains(http.statusCode) {
                        available.append(InstalledTVApp(appId: dialName, name: preset.name, appType: 2))
                        break
                    }
                }
            }
            if !available.isEmpty {
                emit(.installedAppsLoaded(available))
            }
        }
    }

    private func emit(_ event: WebSocketClientEvent) {
        onEvent(event)
    }
}
