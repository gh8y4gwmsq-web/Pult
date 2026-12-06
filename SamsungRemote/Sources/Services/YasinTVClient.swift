import Darwin
import Foundation
import Network
import Security

actor YasinTVClient {
    private enum Mode {
        case none
        case webOS
        case androidTVRemoteV2
        case androidCastDIAL
    }

    private let onEvent: @Sendable (WebSocketClientEvent) -> Void
    private let session: URLSession

    private var activeDevice: TVDevice?
    private var storedClientKey: String?
    private var mode: Mode = .none

    private var webOSClient: LGWebOSClient?
    private var androidRemoteClient: AndroidTVRemoteClient?
    private var castTransport: CastV2Transport?
    private var monitorTask: Task<Void, Never>?

    private var isOnline: Bool = false
    private var castVolumeLevel: Double = 0.25
    private var castMuted: Bool = false
    private var activeTransportId: String?
    private var activeReceiverSessionId: String?
    private var activeMediaSessionId: Int?
    private var nextCastRequestId: Int = 1

    init(onEvent: @escaping @Sendable (WebSocketClientEvent) -> Void) {
        self.onEvent = onEvent
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 3.0
        config.timeoutIntervalForResource = 4.0
        self.session = URLSession(configuration: config)
    }

    func connect(to device: TVDevice, storedToken: String?, forcePairing: Bool = false) {
        tearDown()
        activeDevice = device
        storedClientKey = storedToken
        emit(.statusChanged(.connecting))

        monitorTask = Task { [weak self] in
            await self?.detectModeAndConnect(device: device, token: storedToken, forcePairing: forcePairing)
        }
    }

    func disconnect(userInitiated: Bool = true) {
        tearDown()
        if userInitiated {
            activeDevice = nil
        }
        emit(.statusChanged(.disconnected))
    }

    func ensureConnected() async {
        guard let device = activeDevice else { return }
        switch mode {
        case .webOS:
            await webOSClient?.ensureConnected()
        case .androidTVRemoteV2:
            await androidRemoteClient?.ensureConnected()
        case .androidCastDIAL:
            let reachable = await probeHTTPOrCast(device)
            if reachable {
                if !isOnline {
                    isOnline = true
                    emit(.statusChanged(.connected))
                }
                if castTransport == nil {
                    startCastV2IfOpen(ip: device.ipAddress)
                }
            } else {
                connect(to: device, storedToken: storedClientKey)
            }
        case .none:
            connect(to: device, storedToken: storedClientKey)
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
        guard let device = activeDevice else { return false }

        if mode == .webOS, let webOSClient {
            return await webOSClient.sendKey(key)
        }

        if mode == .androidTVRemoteV2, let androidRemoteClient {
            if await androidRemoteClient.sendKey(key) {
                return true
            }
            // Fall through to Cast v2 only if key is not handled or remote socket isn't ready yet.
            return false
        }

        switch key {
        case .volumeUp:
            let nextLevel = min(1.0, castVolumeLevel + 0.06)
            castVolumeLevel = nextLevel
            return await sendCastReceiverCommand([
                "type": "SET_VOLUME",
                "volume": ["level": nextLevel]
            ])

        case .volumeDown:
            let nextLevel = max(0.0, castVolumeLevel - 0.06)
            castVolumeLevel = nextLevel
            return await sendCastReceiverCommand([
                "type": "SET_VOLUME",
                "volume": ["level": nextLevel]
            ])

        case .mute:
            castMuted.toggle()
            return await sendCastReceiverCommand([
                "type": "SET_VOLUME",
                "volume": ["muted": castMuted]
            ])

        case .play, .playBack:
            return await sendCastMediaCommand(type: "PLAY")

        case .pause:
            return await sendCastMediaCommand(type: "PAUSE")

        case .stop:
            if await sendCastMediaCommand(type: "STOP") {
                return true
            }
            if let sid = await fetchActiveReceiverSessionId() {
                return await sendCastReceiverCommand(["type": "STOP", "sessionId": sid])
            }
            return false

        case .home, .exit:
            if let sid = await fetchActiveReceiverSessionId() {
                return await sendCastReceiverCommand(["type": "STOP", "sessionId": sid])
            }
            return await sendDIALStopYouTubeFallback(device: device)

        default:
            return false
        }
    }

    func sendInputString(_ text: String, finishInput: Bool = false) async -> Bool {
        if mode == .webOS, let webOSClient {
            return await webOSClient.sendInputString(text, finishInput: finishInput)
        }
        if mode == .androidTVRemoteV2, let androidRemoteClient {
            return await androidRemoteClient.sendInputString(text, finishInput: finishInput)
        }
        return false
    }

    func sendInputEnd() async -> Bool {
        if mode == .webOS, let webOSClient {
            return await webOSClient.sendInputEnd()
        }
        if mode == .androidTVRemoteV2, let androidRemoteClient {
            return await androidRemoteClient.sendInputEnd()
        }
        return false
    }

    func requestInstalledApps() async {
        guard let device = activeDevice else { return }
        if mode == .webOS, let webOSClient {
            await webOSClient.requestInstalledApps()
            return
        }
        await populateAvailableAndroidDIALApps(for: device)
    }

    func launchApp(app: TizenApp, matched: InstalledTVApp?) async -> AppLaunchResult {
        guard let device = activeDevice else { return .failed("Yasin TV не выбран") }

        if mode == .webOS, let webOSClient {
            if let matched {
                let res = await webOSClient.launchApp(appId: matched.appId)
                if isSuccess(res) { return res }
            }
            for cid in app.lgAppIds {
                let res = await webOSClient.launchApp(appId: cid)
                if isSuccess(res) { return res }
            }
        }

        // 1. DIAL (fast HTTP confirmation when app exposes DIAL endpoint)
        if let matched, await postDIALAppLaunch(names: [matched.appId, matched.name], device: device) {
            return .confirmed
        }
        if await postDIALAppLaunch(names: app.dialAppNames, device: device) {
            return .confirmed
        }

        // 2. Android TV Remote v2 AppLink Intent (launches installed Android TV packages directly)
        if mode == .androidTVRemoteV2, let androidRemoteClient {
            var links: [String] = []
            if let matched, !matched.appId.isEmpty {
                if matched.appId.contains("://") {
                    links.append(matched.appId)
                } else {
                    links.append("market://launch?id=\(matched.appId)")
                }
            }
            links.append(contentsOf: app.preferredAndroidAppLinks)

            for link in links {
                if await androidRemoteClient.launchAppLink(link) {
                    return .sentNoAck
                }
            }
        }

        // 3. Google Cast v2 Receiver Launch
        if let castAppId = app.castAppId,
           await sendCastReceiverCommand(["type": "LAUNCH", "appId": castAppId]) {
            return .confirmed
        }

        return .failed("Не удалось запустить \(app.name) на Yasin TV")
    }

    func launchInstalledApp(_ installed: InstalledTVApp) async -> AppLaunchResult {
        guard let device = activeDevice else { return .failed("Yasin TV не выбран") }

        if mode == .webOS, let webOSClient {
            let res = await webOSClient.launchApp(appId: installed.appId)
            if isSuccess(res) { return res }
        }

        if await postDIALAppLaunch(names: [installed.appId, installed.name], device: device) {
            return .confirmed
        }

        if mode == .androidTVRemoteV2, let androidRemoteClient {
            let link = installed.appId.contains("://") ? installed.appId : "market://launch?id=\(installed.appId)"
            if await androidRemoteClient.launchAppLink(link) {
                return .sentNoAck
            }
        }

        return .failed("Не удалось запустить \(installed.name) на Yasin TV")
    }

    // MARK: - Protocol Detection & Lifecycle

    private func detectModeAndConnect(device: TVDevice, token: String?, forcePairing: Bool) async {
        let portCheck = await Task.detached(priority: .userInitiated) {
            Self.probePortsPOSIX(ip: device.ipAddress, ports: [3001, 3000, 6466, 6467, 8009, 8008], timeoutMs: 420)
        }.value

        if Task.isCancelled { return }

        // 1. webOS Hub mode (:3001 / :3000)
        if device.port == 3001 || device.port == 3000 || portCheck.contains(3001) || portCheck.contains(3000) {
            mode = .webOS
            let forwarder = LGWebOSClient { [weak self] event in
                Task { [weak self] in
                    await self?.forwardModeEvent(.webOS, event: event)
                }
            }
            self.webOSClient = forwarder
            var adjusted = device
            if adjusted.port == nil {
                adjusted.port = portCheck.contains(3001) ? 3001 : 3000
            }
            await forwarder.connect(to: adjusted, clientKey: token)
            return
        }

        // 2. Android TV Remote Protocol v2 (:6466 / :6467) — full pairing PIN on TV screen + D-Pad/Vol/Keyboard/Apps
        if portCheck.contains(6466) || portCheck.contains(6467) || device.port == 6466 || device.port == 6467 {
            mode = .androidTVRemoteV2
            let remoteV2 = AndroidTVRemoteClient { [weak self] event in
                Task { [weak self] in
                    await self?.forwardModeEvent(.androidTVRemoteV2, event: event)
                }
            }
            self.androidRemoteClient = remoteV2
            if portCheck.contains(8009) {
                startCastV2IfOpen(ip: device.ipAddress)
            }
            await remoteV2.connect(to: device, forcePairing: forcePairing)
            return
        }

        // 3. Google Cast / DIAL fallback (:8009 / :8008)
        mode = .androidCastDIAL
        await runAndroidCastDIALHealthLoop(device: device, castInitiallyOpen: portCheck.contains(8009))
    }

    private func forwardModeEvent(_ expectedMode: Mode, event: WebSocketClientEvent) {
        guard mode == expectedMode else { return }
        emit(event)
    }

    private func runAndroidCastDIALHealthLoop(device: TVDevice, castInitiallyOpen: Bool) async {
        if castInitiallyOpen {
            startCastV2IfOpen(ip: device.ipAddress)
        }

        var attempt = 0
        while !Task.isCancelled {
            let reachable = await probeHTTPOrCast(device)
            if Task.isCancelled { return }

            if reachable {
                if !isOnline {
                    isOnline = true
                    attempt = 0
                    emit(.statusChanged(.connected))
                    await populateAvailableAndroidDIALApps(for: device)
                }
                if castTransport == nil {
                    let castOpen = await Task.detached(priority: .utility) {
                        Self.probePortsPOSIX(ip: device.ipAddress, ports: [8009], timeoutMs: 280).contains(8009)
                    }.value
                    if castOpen {
                        startCastV2IfOpen(ip: device.ipAddress)
                    }
                }
                try? await Task.sleep(for: .seconds(22))
            } else {
                isOnline = false
                attempt += 1
                emit(.statusChanged(.reconnecting(attempt: attempt)))
                try? await Task.sleep(for: .seconds(min(1.5 * Double(attempt), 12.0)))
            }
        }
    }

    private func startCastV2IfOpen(ip: String) {
        castTransport?.stop()
        let transport = CastV2Transport(
            ip: ip,
            onMessage: { [weak self] namespace, payload in
                Task { [weak self] in
                    await self?.handleCastMessage(namespace: namespace, payload: payload)
                }
            },
            onDisconnect: { [weak self] in
                Task { [weak self] in
                    await self?.handleCastDisconnected()
                }
            }
        )
        self.castTransport = transport
        transport.start()
    }

    private func handleCastDisconnected() {
        castTransport = nil
        activeTransportId = nil
        activeReceiverSessionId = nil
        activeMediaSessionId = nil
    }

    private func handleCastMessage(namespace: String, payload: String) {
        guard let data = payload.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }

        let type = json["type"] as? String ?? ""
        if type == "PING" {
            castTransport?.sendJSON(namespace: "urn:x-cast:com.google.cast.tp.heartbeat", destination: "receiver-0", object: ["type": "PONG"])
            return
        }

        if namespace == "urn:x-cast:com.google.cast.receiver",
           type == "RECEIVER_STATUS",
           let status = json["status"] as? [String: Any] {
            if let volume = status["volume"] as? [String: Any] {
                if let level = volume["level"] as? Double {
                    castVolumeLevel = level
                }
                if let muted = volume["muted"] as? Bool {
                    castMuted = muted
                }
            }
            if let applications = status["applications"] as? [[String: Any]],
               let first = applications.first {
                activeTransportId = first["transportId"] as? String
                activeReceiverSessionId = first["sessionId"] as? String
                if let transportId = activeTransportId {
                    castTransport?.ensureConnectedToApp(transportId: transportId)
                }
            } else {
                activeTransportId = nil
                activeReceiverSessionId = nil
                activeMediaSessionId = nil
            }
        }

        if namespace == "urn:x-cast:com.google.cast.media",
           type == "MEDIA_STATUS",
           let statuses = json["status"] as? [[String: Any]],
           let first = statuses.first,
           let mediaSessionId = first["mediaSessionId"] as? Int {
            activeMediaSessionId = mediaSessionId
        }
    }

    private func sendCastReceiverCommand(_ payload: [String: Any]) async -> Bool {
        guard let transport = castTransport, transport.isReady else { return false }
        var body = payload
        body["requestId"] = nextCastRequestId
        nextCastRequestId += 1
        return transport.sendJSON(
            namespace: "urn:x-cast:com.google.cast.receiver",
            destination: "receiver-0",
            object: body
        )
    }

    private func sendCastMediaCommand(type: String) async -> Bool {
        guard let transport = castTransport,
              transport.isReady,
              let transportId = activeTransportId else {
            return false
        }
        var body: [String: Any] = [
            "type": type,
            "requestId": nextCastRequestId
        ]
        nextCastRequestId += 1
        if let mediaSessionId = activeMediaSessionId {
            body["mediaSessionId"] = mediaSessionId
        }
        transport.ensureConnectedToApp(transportId: transportId)
        return transport.sendJSON(
            namespace: "urn:x-cast:com.google.cast.media",
            destination: transportId,
            object: body
        )
    }

    private func fetchActiveReceiverSessionId() async -> String? {
        activeReceiverSessionId
    }

    private func sendDIALStopYouTubeFallback(device: TVDevice) async -> Bool {
        for base in dialBaseURLs(for: device) {
            let norm = base.hasSuffix("/") ? base : base + "/"
            guard let url = URL(string: "\(norm)YouTube/run") else { continue }
            var req = URLRequest(url: url)
            req.httpMethod = "DELETE"
            req.timeoutInterval = 2.0
            if let (_, resp) = try? await session.data(for: req),
               let http = resp as? HTTPURLResponse,
               (200..<300).contains(http.statusCode) {
                return true
            }
        }
        return false
    }

    // MARK: - HTTP / DIAL Helpers

    private func probeHTTPOrCast(_ device: TVDevice) async -> Bool {
        if castTransport?.isReady == true {
            return true
        }
        if let eurekaURL = URL(string: "http://\(device.ipAddress):8008/setup/eureka_info") {
            var req = URLRequest(url: eurekaURL)
            req.timeoutInterval = 2.0
            if let (_, resp) = try? await session.data(for: req),
               let http = resp as? HTTPURLResponse,
               (200..<500).contains(http.statusCode) {
                return true
            }
        }
        if let ytURL = URL(string: "http://\(device.ipAddress):8008/apps/YouTube") {
            var req = URLRequest(url: ytURL)
            req.timeoutInterval = 2.0
            if let (_, resp) = try? await session.data(for: req),
               let http = resp as? HTTPURLResponse,
               (200..<500).contains(http.statusCode) {
                return true
            }
        }
        return false
    }

    private func dialBaseURLs(for device: TVDevice) -> [String] {
        var urls: [String] = []
        if let saved = device.dialApplicationURL, !saved.isEmpty {
            urls.append(saved)
        }
        let ip = device.ipAddress
        urls.append("http://\(ip):8008/apps/")
        urls.append("http://\(ip):8080/ws/apps/")
        urls.append("http://\(ip):56789/apps/")
        urls.append("http://\(ip):36277/apps/")
        return urls
    }

    private func postDIALAppLaunch(names: [String], device: TVDevice) async -> Bool {
        for base in dialBaseURLs(for: device) {
            let normalized = base.hasSuffix("/") ? base : base + "/"
            for name in names {
                guard let encoded = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
                      let url = URL(string: "\(normalized)\(encoded)") else {
                    continue
                }
                var req = URLRequest(url: url)
                req.httpMethod = "POST"
                req.timeoutInterval = 2.6
                req.setValue("0", forHTTPHeaderField: "Content-Length")
                if let (_, resp) = try? await session.data(for: req),
                   let http = resp as? HTTPURLResponse,
                   (200..<300).contains(http.statusCode) {
                    return true
                }
            }
        }
        return false
    }

    private func populateAvailableAndroidDIALApps(for device: TVDevice) async {
        let base = (device.dialApplicationURL?.isEmpty == false)
            ? device.dialApplicationURL!
            : "http://\(device.ipAddress):8008/apps/"
        let normalized = base.hasSuffix("/") ? base : base + "/"

        var found: [InstalledTVApp] = []
        for preset in TizenApp.defaults {
            var added = false
            for dialName in preset.dialAppNames {
                guard let encoded = dialName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
                      let url = URL(string: "\(normalized)\(encoded)") else { continue }
                var req = URLRequest(url: url)
                req.httpMethod = "GET"
                req.timeoutInterval = 1.2
                if let (_, resp) = try? await session.data(for: req),
                   let http = resp as? HTTPURLResponse,
                   (200..<300).contains(http.statusCode) {
                    found.append(InstalledTVApp(appId: dialName, name: preset.name, appType: 2))
                    added = true
                    break
                }
            }
            if !added, preset.castAppId != nil, castTransport?.isReady == true {
                found.append(InstalledTVApp(appId: preset.dialAppNames.first ?? preset.name, name: preset.name, appType: 2))
            }
        }

        if !found.isEmpty {
            emit(.installedAppsLoaded(found))
        }
    }

    private func isSuccess(_ result: AppLaunchResult) -> Bool {
        switch result {
        case .confirmed, .sentNoAck:
            return true
        case .failed:
            return false
        }
    }

    private func tearDown() {
        monitorTask?.cancel()
        monitorTask = nil
        if let webOSClient {
            Task {
                await webOSClient.disconnect(userInitiated: true)
            }
        }
        webOSClient = nil
        if let androidRemoteClient {
            Task {
                await androidRemoteClient.disconnect(userInitiated: true)
            }
        }
        androidRemoteClient = nil
        castTransport?.stop()
        castTransport = nil
        activeTransportId = nil
        activeReceiverSessionId = nil
        activeMediaSessionId = nil
        isOnline = false
        mode = .none
    }

    private func emit(_ event: WebSocketClientEvent) {
        onEvent(event)
    }

    private nonisolated static func probePortsPOSIX(ip: String, ports: [UInt16], timeoutMs: Int32) -> Set<UInt16> {
        var targetInAddr = in_addr()
        guard Darwin.inet_pton(AF_INET, ip, &targetInAddr) == 1 else { return [] }

        var sockets: [Int32] = []
        var activePorts: [UInt16] = []
        var openPorts = Set<UInt16>()

        for port in ports {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
            guard fd >= 0 else { continue }

            let flags = Darwin.fcntl(fd, F_GETFL, 0)
            _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK)

            var noSigPipe: Int32 = 1
            _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr = targetInAddr

            let res = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if res == 0 {
                openPorts.insert(port)
                Darwin.close(fd)
            } else if errno == EINPROGRESS {
                sockets.append(fd)
                activePorts.append(port)
            } else {
                Darwin.close(fd)
            }
        }

        guard !sockets.isEmpty else { return openPorts }
        defer {
            for fd in sockets where fd >= 0 {
                Darwin.close(fd)
            }
        }

        var pollFds = sockets.map { pollfd(fd: $0, events: Int16(POLLOUT), revents: 0) }
        var remaining = timeoutMs
        var unresolved = sockets.count

        while remaining > 0 && unresolved > 0 {
            if Task.isCancelled { break }
            let start = DispatchTime.now().uptimeNanoseconds
            let count = pollFds.withUnsafeMutableBufferPointer { buf -> Int32 in
                guard let base = buf.baseAddress else { return -1 }
                return Darwin.poll(base, nfds_t(buf.count), min(remaining, 60))
            }
            let elapsed = Int32((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
            remaining -= max(elapsed, 15)

            guard count > 0 else {
                if count < 0 && errno != EINTR { break }
                continue
            }

            for i in 0..<pollFds.count where pollFds[i].fd >= 0 && pollFds[i].revents != 0 {
                var sockErr: Int32 = 0
                var len = socklen_t(MemoryLayout<Int32>.size)
                if Darwin.getsockopt(pollFds[i].fd, SOL_SOCKET, SO_ERROR, &sockErr, &len) == 0,
                   sockErr == 0,
                   (pollFds[i].revents & Int16(POLLOUT)) != 0 {
                    openPorts.insert(activePorts[i])
                }
                Darwin.close(pollFds[i].fd)
                sockets[i] = -1
                pollFds[i].fd = -1
                unresolved -= 1
            }
        }
        return openPorts
    }
}

// MARK: - Swift 6 Queue-Confined Google Cast v2 TLS Transport (:8009)

private final class CastV2Transport: @unchecked Sendable {
    private let ip: String
    private let queue = DispatchQueue(label: "com.samsungremote.yasin.castv2", qos: .userInitiated)
    private let onMessage: @Sendable (String, String) -> Void
    private let onDisconnect: @Sendable () -> Void

    private var connection: NWConnection?
    private var receiveBuffer = Data()
    private var heartbeatTimer: DispatchSourceTimer?
    private var connectedTransports = Set<String>()
    private var readyFlag = false
    private var stopped = false

    var isReady: Bool {
        queue.sync { readyFlag }
    }

    init(
        ip: String,
        onMessage: @escaping @Sendable (String, String) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) {
        self.ip = ip
        self.onMessage = onMessage
        self.onDisconnect = onDisconnect
    }

    func start() {
        queue.async { [weak self] in
            guard let self, !self.stopped else { return }
            let tlsOptions = NWProtocolTLS.Options()
            sec_protocol_options_set_verify_block(
                tlsOptions.securityProtocolOptions,
                { _, _, complete in
                    complete(true)
                },
                self.queue
            )

            let params = NWParameters(tls: tlsOptions, tcp: NWProtocolTCP.Options())
            let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(self.ip), port: 8009)
            let conn = NWConnection(to: endpoint, using: params)
            self.connection = conn

            conn.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.readyFlag = true
                    self.performInitialHandshake()
                    self.startHeartbeat()
                    self.readNextChunk()
                case .failed, .cancelled:
                    self.readyFlag = false
                    self.heartbeatTimer?.cancel()
                    self.heartbeatTimer = nil
                    if !self.stopped {
                        self.stopped = true
                        self.onDisconnect()
                    }
                default:
                    break
                }
            }
            conn.start(queue: self.queue)
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.stopped = true
            self.readyFlag = false
            self.heartbeatTimer?.cancel()
            self.heartbeatTimer = nil
            self.connection?.cancel()
            self.connection = nil
        }
    }

    func ensureConnectedToApp(transportId: String) {
        queue.async { [weak self] in
            guard let self, self.readyFlag, !self.connectedTransports.contains(transportId) else { return }
            self.connectedTransports.insert(transportId)
            self.writeJSONInternal(
                namespace: "urn:x-cast:com.google.cast.tp.connection",
                destination: transportId,
                object: ["type": "CONNECT"]
            )
        }
    }

    @discardableResult
    func sendJSON(namespace: String, destination: String, object: [String: Any]) -> Bool {
        guard let jsonData = try? JSONSerialization.data(withJSONObject: object),
              let jsonText = String(data: jsonData, encoding: .utf8) else {
            return false
        }
        queue.async { [weak self] in
            guard let self, self.readyFlag else { return }
            self.writeFrameInternal(namespace: namespace, destination: destination, payloadText: jsonText)
        }
        return true
    }

    private func performInitialHandshake() {
        writeJSONInternal(
            namespace: "urn:x-cast:com.google.cast.tp.connection",
            destination: "receiver-0",
            object: ["type": "CONNECT"]
        )
        writeJSONInternal(
            namespace: "urn:x-cast:com.google.cast.receiver",
            destination: "receiver-0",
            object: ["type": "GET_STATUS", "requestId": 1]
        )
    }

    private func startHeartbeat() {
        heartbeatTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler { [weak self] in
            guard let self, self.readyFlag, !self.stopped else { return }
            self.writeJSONInternal(
                namespace: "urn:x-cast:com.google.cast.tp.heartbeat",
                destination: "receiver-0",
                object: ["type": "PING"]
            )
        }
        timer.resume()
        self.heartbeatTimer = timer
    }

    private func readNextChunk() {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self, !self.stopped else { return }
            if let data, !data.isEmpty {
                self.receiveBuffer.append(data)
                self.processBufferedFrames()
            }
            if error != nil || isComplete {
                self.readyFlag = false
                self.stopped = true
                self.onDisconnect()
                return
            }
            self.readNextChunk()
        }
    }

    private func processBufferedFrames() {
        while receiveBuffer.count >= 4 {
            let b0 = UInt32(receiveBuffer[receiveBuffer.startIndex])
            let b1 = UInt32(receiveBuffer[receiveBuffer.startIndex + 1])
            let b2 = UInt32(receiveBuffer[receiveBuffer.startIndex + 2])
            let b3 = UInt32(receiveBuffer[receiveBuffer.startIndex + 3])
            let frameLength = Int((b0 << 24) | (b1 << 16) | (b2 << 8) | b3)

            guard frameLength > 0, frameLength < 1_048_576 else {
                receiveBuffer.removeAll()
                return
            }
            guard receiveBuffer.count >= 4 + frameLength else { return }

            let payloadSlice = receiveBuffer.subdata(in: (receiveBuffer.startIndex + 4)..<(receiveBuffer.startIndex + 4 + frameLength))
            receiveBuffer.removeFirst(4 + frameLength)

            if let (ns, text) = decodeCastMessage(payloadSlice) {
                onMessage(ns, text)
            }
        }
    }

    private func writeJSONInternal(namespace: String, destination: String, object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else {
            return
        }
        writeFrameInternal(namespace: namespace, destination: destination, payloadText: text)
    }

    private func writeFrameInternal(namespace: String, destination: String, payloadText: String) {
        guard let conn = connection, readyFlag, !stopped else { return }
        let pb = encodeCastMessage(
            sourceId: "sender-0",
            destinationId: destination,
            namespace: namespace,
            payloadText: payloadText
        )
        var lengthPrefix = UInt32(pb.count).bigEndian
        var framed = Data(bytes: &lengthPrefix, count: 4)
        framed.append(pb)
        conn.send(content: framed, completion: .contentProcessed { _ in })
    }

    private func encodeCastMessage(
        sourceId: String,
        destinationId: String,
        namespace: String,
        payloadText: String
    ) -> Data {
        var out = Data()
        out.append(contentsOf: [0x08, 0x00])
        appendLengthDelimited(field: 2, string: sourceId, to: &out)
        appendLengthDelimited(field: 3, string: destinationId, to: &out)
        appendLengthDelimited(field: 4, string: namespace, to: &out)
        out.append(contentsOf: [0x28, 0x00])
        appendLengthDelimited(field: 6, string: payloadText, to: &out)
        return out
    }

    private func appendLengthDelimited(field: UInt8, string: String, to data: inout Data) {
        let bytes = Data(string.utf8)
        data.append((field << 3) | 2)
        appendVarint(bytes.count, to: &data)
        data.append(bytes)
    }

    private func appendVarint(_ value: Int, to data: inout Data) {
        var v = UInt64(max(0, value))
        while v >= 0x80 {
            data.append(UInt8((v & 0x7F) | 0x80))
            v >>= 7
        }
        data.append(UInt8(v))
    }

    private func decodeCastMessage(_ data: Data) -> (String, String)? {
        var idx = data.startIndex
        let end = data.endIndex
        var namespace: String?
        var payloadText: String?

        func readVarint() -> UInt64? {
            var shift: UInt64 = 0
            var result: UInt64 = 0
            while idx < end {
                let byte = data[idx]
                idx = data.index(after: idx)
                result |= UInt64(byte & 0x7F) << shift
                if (byte & 0x80) == 0 {
                    return result
                }
                shift += 7
                if shift >= 64 { return nil }
            }
            return nil
        }

        while idx < end {
            guard let tag = readVarint() else { break }
            let fieldNumber = Int(tag >> 3)
            let wireType = Int(tag & 0x07)

            switch wireType {
            case 0:
                guard readVarint() != nil else { return nil }
            case 2:
                guard let lenU64 = readVarint() else { return nil }
                let len = Int(lenU64)
                guard len >= 0, data.distance(from: idx, to: end) >= len else { return nil }
                let sliceEnd = data.index(idx, offsetBy: len)
                let chunk = data[idx..<sliceEnd]
                idx = sliceEnd
                if fieldNumber == 4 {
                    namespace = String(data: chunk, encoding: .utf8)
                } else if fieldNumber == 6 {
                    payloadText = String(data: chunk, encoding: .utf8)
                }
            case 1:
                guard data.distance(from: idx, to: end) >= 8 else { return nil }
                idx = data.index(idx, offsetBy: 8)
            case 5:
                guard data.distance(from: idx, to: end) >= 4 else { return nil }
                idx = data.index(idx, offsetBy: 4)
            default:
                return nil
            }
        }

        guard let namespace, let payloadText else { return nil }
        return (namespace, payloadText)
    }
}
