import Darwin
import Foundation

actor DIALClient {
    private let onEvent: @Sendable (WebSocketClientEvent) -> Void
    private let session: URLSession

    private var activeDevice: TVDevice?
    private var isOnline: Bool = false
    private var monitorTask: Task<Void, Never>?
    private var androidRemoteClient: AndroidTVRemoteClient?
    private var usesAndroidRemoteV2: Bool = false

    init(onEvent: @escaping @Sendable (WebSocketClientEvent) -> Void) {
        self.onEvent = onEvent
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 3.0
        config.timeoutIntervalForResource = 4.0
        self.session = URLSession(configuration: config)
    }

    func connect(to device: TVDevice, forcePairing: Bool = false) {
        tearDown()
        activeDevice = device
        emit(.statusChanged(.connecting))

        monitorTask = Task { [weak self] in
            await self?.detectAndConnect(device: device, forcePairing: forcePairing)
        }
    }

    func disconnect() {
        tearDown()
        activeDevice = nil
        emit(.statusChanged(.disconnected))
    }

    func ensureConnected() async {
        guard let device = activeDevice else { return }
        if usesAndroidRemoteV2, let androidRemoteClient {
            await androidRemoteClient.ensureConnected()
            return
        }
        if await probe(device) {
            if !isOnline {
                isOnline = true
                emit(.statusChanged(.connected))
            }
        } else {
            connect(to: device)
        }
    }

    func submitPairingCode(_ code: String) async -> AndroidTVPairingSubmitResult {
        guard let androidRemoteClient else {
            return .failed("Android TV Remote v2 не активен")
        }
        return await androidRemoteClient.submitPairingCode(code)
    }

    func cancelPairing() async {
        await androidRemoteClient?.cancelPairing()
    }

    func sendKey(_ key: RemoteKey) async -> Bool {
        guard usesAndroidRemoteV2, let androidRemoteClient else { return false }
        return await androidRemoteClient.sendKey(key)
    }

    func sendInputString(_ text: String, finishInput: Bool = false) async -> Bool {
        guard usesAndroidRemoteV2, let androidRemoteClient else { return false }
        return await androidRemoteClient.sendInputString(text, finishInput: finishInput)
    }

    func sendInputEnd() async -> Bool {
        guard usesAndroidRemoteV2, let androidRemoteClient else { return false }
        return await androidRemoteClient.sendInputEnd()
    }

    /// Launches an app using UPnP DIAL or Android TV Remote v2 AppLink Intent.
    func launchApp(
        dialAppNames: [String],
        androidLinks: [String] = [],
        for device: TVDevice? = nil
    ) async -> AppLaunchResult {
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

        if usesAndroidRemoteV2, let androidRemoteClient {
            for link in androidLinks {
                if await androidRemoteClient.launchAppLink(link) {
                    return .sentNoAck
                }
            }
        }

        return .failed("Не удалось запустить приложение")
    }

    // MARK: - Protocol Detection & Helpers

    private func detectAndConnect(device: TVDevice, forcePairing: Bool) async {
        let openPorts = await Task.detached(priority: .userInitiated) {
            Self.probeAndroidRemotePorts(ip: device.ipAddress)
        }.value

        if Task.isCancelled { return }

        if openPorts.contains(6466) || openPorts.contains(6467) || device.port == 6466 || device.port == 6467 {
            usesAndroidRemoteV2 = true
            let remote = AndroidTVRemoteClient { [weak self] event in
                Task { [weak self] in
                    await self?.forwardRemoteEvent(event)
                }
            }
            self.androidRemoteClient = remote
            await remote.connect(to: device, forcePairing: forcePairing)
            return
        }

        usesAndroidRemoteV2 = false
        await runHealthLoop(device: device)
    }

    private func forwardRemoteEvent(_ event: WebSocketClientEvent) {
        guard usesAndroidRemoteV2 else { return }
        emit(event)
    }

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

    private func tearDown() {
        monitorTask?.cancel()
        monitorTask = nil
        if let androidRemoteClient {
            Task {
                await androidRemoteClient.disconnect(userInitiated: true)
            }
        }
        androidRemoteClient = nil
        usesAndroidRemoteV2 = false
        isOnline = false
    }

    private func emit(_ event: WebSocketClientEvent) {
        onEvent(event)
    }

    private nonisolated static func probeAndroidRemotePorts(ip: String) -> Set<UInt16> {
        var addrIn = in_addr()
        guard Darwin.inet_pton(AF_INET, ip, &addrIn) == 1 else { return [] }

        var open = Set<UInt16>()
        for port in [UInt16(6466), UInt16(6467)] {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
            guard fd >= 0 else { continue }

            let flags = Darwin.fcntl(fd, F_GETFL, 0)
            _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK)

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr = addrIn

            let res = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if res == 0 {
                open.insert(port)
            } else if errno == EINPROGRESS {
                var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                if Darwin.poll(&pfd, 1, 360) > 0 {
                    var sockErr: Int32 = 0
                    var len = socklen_t(MemoryLayout<Int32>.size)
                    if Darwin.getsockopt(fd, SOL_SOCKET, SO_ERROR, &sockErr, &len) == 0,
                       sockErr == 0,
                       (pfd.revents & Int16(POLLOUT)) != 0 {
                        open.insert(port)
                    }
                }
            }
            Darwin.close(fd)
        }
        return open
    }
}
