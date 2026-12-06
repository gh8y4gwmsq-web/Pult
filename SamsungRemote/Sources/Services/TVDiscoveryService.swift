import Darwin
import Foundation
import Network

enum DiscoveryError: LocalizedError, Sendable {
    case invalidIPAddress
    case unreachable(String)
    case invalidResponse
    case socketCreationFailed(Int32)

    var errorDescription: String? {
        switch self {
        case .invalidIPAddress:
            return "Некорректный IPv4-адрес. Пример: 192.168.1.50"
        case .unreachable(let ip):
            return "Телевизор \(ip) не отвечает по сети. Убедитесь, что ТВ включён и находится в той же сети Wi-Fi."
        case .invalidResponse:
            return "Устройство ответило в неожиданном формате."
        case .socketCreationFailed(let code):
            return "Не удалось открыть UDP-сокет для поиска SSDP (код \(code))."
        }
    }
}

private struct SSDPCandidate: Hashable, Sendable {
    let ip: String
    let locationURL: String?
    let serverHeader: String?
    let searchTarget: String?
}

private struct SamsungRESTInfoResponse: Decodable, Sendable {
    struct DevicePayload: Decodable, Sendable {
        let type: String?
        let name: String?
        let modelName: String?
        let wifiMac: String?
        let mac: String?
        let id: String?
        let os: String?

        enum CodingKeys: String, CodingKey {
            case type
            case name
            case modelName
            case wifiMac
            case mac
            case id
            case os
        }
    }

    let id: String?
    let name: String?
    let device: DevicePayload?
}

actor TVDiscoveryService {
    private let session: URLSession

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 2.6
        config.timeoutIntervalForResource = 3.6
        config.waitsForConnectivity = false
        self.session = URLSession(configuration: config)
    }

    /// Discovers Smart TVs of multiple brands (Samsung, LG webOS, Roku, Sony Bravia, Philips, Google TV / DIAL)
    /// via SSDP multicast (239.255.255.250:1900) and Bonjour mDNS browsing, then probes each IP for brand/model/MAC/DIAL URL.
    func discoverTVs(timeoutSeconds: Double = 3.2) async -> [TVDevice] {
        async let ssdpTask = Task.detached(priority: .userInitiated) {
            Self.performSSDPSearch(timeoutSeconds: timeoutSeconds)
        }.value
        async let mdnsTask = discoverViaBonjour(timeoutSeconds: min(timeoutSeconds, 2.6))

        let (ssdpCandidates, mdnsIPs) = await (ssdpTask, mdnsTask)

        var candidatesByIP: [String: SSDPCandidate] = [:]
        for item in ssdpCandidates {
            if let existing = candidatesByIP[item.ip] {
                candidatesByIP[item.ip] = SSDPCandidate(
                    ip: item.ip,
                    locationURL: existing.locationURL ?? item.locationURL,
                    serverHeader: existing.serverHeader ?? item.serverHeader,
                    searchTarget: existing.searchTarget ?? item.searchTarget
                )
            } else {
                candidatesByIP[item.ip] = item
            }
        }
        for ip in mdnsIPs where candidatesByIP[ip] == nil {
            candidatesByIP[ip] = SSDPCandidate(ip: ip, locationURL: nil, serverHeader: nil, searchTarget: nil)
        }

        guard !candidatesByIP.isEmpty else { return [] }

        var found: [TVDevice] = []
        await withTaskGroup(of: TVDevice?.self) { group in
            for candidate in candidatesByIP.values {
                group.addTask { [weak self] in
                    guard let self else { return nil }
                    return await self.probeCandidate(candidate)
                }
            }
            for await device in group {
                if let device {
                    found.append(device)
                }
            }
        }

        var seenKeys = Set<String>()
        let unique = found.filter { device in
            let key = "\(device.brand.rawValue)|\(device.ipAddress)"
            return seenKeys.insert(key).inserted
        }
        return unique.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Probes a manually entered IP address (auto-detecting brand when preferredBrand == nil).
    func fetchDeviceInfo(
        ipAddress: String,
        preferredBrand: TVBrand? = nil,
        psk: String? = nil
    ) async throws -> TVDevice {
        let cleanIP = ipAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard TVDevice.isValidIPv4(cleanIP) else {
            throw DiscoveryError.invalidIPAddress
        }

        if let preferredBrand {
            switch preferredBrand {
            case .samsung:
                if let dev = try? await fetchSamsungInfo(ipAddress: cleanIP) { return dev }
            case .lg:
                if let dev = await probeLGWebOS(ipAddress: cleanIP, ssdpXML: nil) { return dev }
            case .roku:
                if let dev = await probeRoku(ipAddress: cleanIP) { return dev }
            case .sony:
                if let dev = await probeSonyBravia(ipAddress: cleanIP, psk: psk) { return dev }
            case .philips:
                if let dev = await probePhilips(ipAddress: cleanIP) { return dev }
            case .dial:
                if let dev = await probeGoogleCastOrDIAL(ipAddress: cleanIP, locationURL: nil) { return dev }
            }
            throw DiscoveryError.unreachable(cleanIP)
        }

        let candidate = SSDPCandidate(ip: cleanIP, locationURL: nil, serverHeader: nil, searchTarget: nil)
        if let detected = await probeCandidate(candidate) {
            return detected
        }
        throw DiscoveryError.unreachable(cleanIP)
    }

    /// Probes whether a Samsung app ID is installed/running and attempts REST launch on HTTPS :8002 and HTTP :8001.
    func isSamsungAppInstalled(ipAddress: String, appId: String) async -> Bool {
        let cleanIP = ipAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let encoded = appId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else {
            return false
        }

        if let httpURL = URL(string: "http://\(cleanIP):8001/api/v2/applications/\(encoded)") {
            var req = URLRequest(url: httpURL)
            req.httpMethod = "GET"
            req.timeoutInterval = 1.6
            if let (_, response) = try? await session.data(for: req),
               let http = response as? HTTPURLResponse,
               (200..<300).contains(http.statusCode) {
                return true
            }
        }
        return false
    }

    func launchAppViaREST(ipAddress: String, appId: String) async -> Bool {
        let cleanIP = ipAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let encodedAppId = appId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else {
            return false
        }

        if let httpsURL = URL(string: "https://\(cleanIP):8002/api/v2/applications/\(encodedAppId)") {
            let tlsDelegate = LocalTVTLSSessionDelegate(allowedHost: cleanIP, allowedPorts: [8002])
            let tlsConfig = URLSessionConfiguration.ephemeral
            tlsConfig.timeoutIntervalForRequest = 2.5
            let tlsSession = URLSession(configuration: tlsConfig, delegate: tlsDelegate, delegateQueue: nil)
            defer { tlsSession.invalidateAndCancel() }

            var request = URLRequest(url: httpsURL)
            request.httpMethod = "POST"
            request.timeoutInterval = 2.5
            request.setValue("0", forHTTPHeaderField: "Content-Length")

            if let (_, response) = try? await tlsSession.data(for: request),
               let http = response as? HTTPURLResponse,
               (200..<300).contains(http.statusCode) {
                return true
            }
        }

        if let httpURL = URL(string: "http://\(cleanIP):8001/api/v2/applications/\(encodedAppId)") {
            var request = URLRequest(url: httpURL)
            request.httpMethod = "POST"
            request.timeoutInterval = 2.5
            request.setValue("0", forHTTPHeaderField: "Content-Length")

            if let (_, response) = try? await session.data(for: request),
               let http = response as? HTTPURLResponse,
               (200..<300).contains(http.statusCode) {
                return true
            }
        }

        return false
    }

    // MARK: - Multi-Brand Candidate Probe

    private func probeCandidate(_ candidate: SSDPCandidate) async -> TVDevice? {
        let ip = candidate.ip
        let locationXML = await fetchLocationMetadata(from: candidate.locationURL)

        // 1. Samsung Tizen (:8001)
        if let samsung = try? await fetchSamsungInfo(ipAddress: ip) {
            var updated = samsung
            updated.dialApplicationURL = locationXML?.applicationURL
            return updated
        }

        // 2. Roku ECP (:8060)
        if let roku = await probeRoku(ipAddress: ip) {
            return roku
        }

        // 3. LG webOS (ports 3001 / 3000 or SSDP hint)
        let hintedLG = (candidate.serverHeader?.localizedCaseInsensitiveContains("webos") == true) ||
            (candidate.searchTarget?.localizedCaseInsensitiveContains("lge-com") == true) ||
            (locationXML?.manufacturer?.localizedCaseInsensitiveContains("LG") == true)
        if let lg = await probeLGWebOS(ipAddress: ip, ssdpXML: locationXML, skipPortProbeIfHinted: hintedLG) {
            return lg
        }

        // 4. Sony Bravia (/sony/system)
        let hintedSony = (candidate.searchTarget?.localizedCaseInsensitiveContains("sony") == true) ||
            (locationXML?.manufacturer?.localizedCaseInsensitiveContains("Sony") == true)
        if let sony = await probeSonyBravia(ipAddress: ip, psk: nil, ssdpXML: locationXML, hinted: hintedSony) {
            return sony
        }

        // 5. Philips JointSpace (:1925 / :1926)
        if let philips = await probePhilips(ipAddress: ip, ssdpXML: locationXML) {
            return philips
        }

        // 6. Google Cast / Universal DIAL (:8008 or SSDP Application-URL)
        if let dial = await probeGoogleCastOrDIAL(ipAddress: ip, locationURL: candidate.locationURL, ssdpXML: locationXML) {
            return dial
        }

        return nil
    }

    // MARK: - Brand Specific Probes

    private func fetchSamsungInfo(ipAddress: String) async throws -> TVDevice {
        guard let url = URL(string: "http://\(ipAddress):8001/api/v2/") else {
            throw DiscoveryError.invalidIPAddress
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 2.2
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let decoded = try? JSONDecoder().decode(SamsungRESTInfoResponse.self, from: data) else {
            throw DiscoveryError.invalidResponse
        }

        let rawName = decoded.device?.name ?? decoded.name ?? "Samsung Smart TV"
        let cleanedName = rawName.replacingOccurrences(of: "[TV] ", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        let model = decoded.device?.modelName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let mac = TVDevice.normalizeMAC(decoded.device?.wifiMac ?? decoded.device?.mac)
        let uuid = decoded.device?.id ?? decoded.id
        let os = decoded.device?.os ?? "Tizen"

        return TVDevice(
            brand: .samsung,
            tvUUID: uuid,
            name: cleanedName.isEmpty ? "Samsung Smart TV" : cleanedName,
            modelName: (model?.isEmpty == false) ? model! : "Samsung Tizen TV",
            ipAddress: ipAddress,
            port: 8002,
            macAddress: mac,
            osVersion: os
        )
    }

    private func probeLGWebOS(
        ipAddress: String,
        ssdpXML: UPnPDeviceXML?,
        skipPortProbeIfHinted: Bool = false
    ) async -> TVDevice? {
        let port3001Open = await isTCPPortOpen(ip: ipAddress, port: 3001, timeout: 0.9)
        let port3000Open = port3001Open ? true : await isTCPPortOpen(ip: ipAddress, port: 3000, timeout: 0.9)

        guard port3001Open || port3000Open || skipPortProbeIfHinted else {
            return nil
        }

        let name = ssdpXML?.friendlyName ?? "LG webOS TV"
        let model = ssdpXML?.modelName ?? "webOS Smart TV"

        return TVDevice(
            brand: .lg,
            tvUUID: ssdpXML?.udn,
            name: name,
            modelName: model,
            ipAddress: ipAddress,
            port: port3001Open ? 3001 : 3000,
            osVersion: "webOS",
            dialApplicationURL: ssdpXML?.applicationURL
        )
    }

    private func probeRoku(ipAddress: String) async -> TVDevice? {
        guard let url = URL(string: "http://\(ipAddress):8060/query/device-info") else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 2.0

        guard let (data, response) = try? await session.data(for: req),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            return nil
        }

        let parsed = SimpleTagXMLParser.parse(data: data, tags: [
            "friendly-device-name", "user-device-name", "model-name", "wifi-mac", "ethernet-mac", "udn", "software-version"
        ])
        let name = parsed["user-device-name"] ?? parsed["friendly-device-name"] ?? "Roku TV"
        let model = parsed["model-name"] ?? "Roku"
        let mac = TVDevice.normalizeMAC(parsed["wifi-mac"] ?? parsed["ethernet-mac"])

        return TVDevice(
            brand: .roku,
            tvUUID: parsed["udn"],
            name: name,
            modelName: model,
            ipAddress: ipAddress,
            port: 8060,
            macAddress: mac,
            osVersion: "Roku OS"
        )
    }

    private func probeSonyBravia(
        ipAddress: String,
        psk: String?,
        ssdpXML: UPnPDeviceXML? = nil,
        hinted: Bool = false
    ) async -> TVDevice? {
        guard let url = URL(string: "http://\(ipAddress)/sony/system") else { return nil }
        let payload: [String: Any] = [
            "method": "getInterfaceInformation",
            "id": 1,
            "params": [],
            "version": "1.0"
        ]

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 2.0
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let psk, !psk.isEmpty {
            req.setValue(psk, forHTTPHeaderField: "X-Auth-PSK")
        }
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        guard let (data, response) = try? await session.data(for: req),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) || http.statusCode == 401 || http.statusCode == 403 else {
            if hinted {
                return TVDevice(
                    brand: .sony,
                    tvUUID: ssdpXML?.udn,
                    name: ssdpXML?.friendlyName ?? "Sony Bravia TV",
                    modelName: ssdpXML?.modelName ?? "BRAVIA",
                    ipAddress: ipAddress,
                    port: 80,
                    osVersion: "BRAVIA",
                    dialApplicationURL: ssdpXML?.applicationURL,
                    psk: psk
                )
            }
            return nil
        }

        var model = ssdpXML?.modelName ?? "BRAVIA"
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let result = json["result"] as? [[String: Any]],
           let first = result.first,
           let parsedModel = first["modelName"] as? String,
           !parsedModel.isEmpty {
            model = parsedModel
        }

        return TVDevice(
            brand: .sony,
            tvUUID: ssdpXML?.udn,
            name: ssdpXML?.friendlyName ?? "Sony \(model)",
            modelName: model,
            ipAddress: ipAddress,
            port: 80,
            osVersion: "BRAVIA",
            dialApplicationURL: ssdpXML?.applicationURL,
            psk: psk
        )
    }

    private func probePhilips(ipAddress: String, ssdpXML: UPnPDeviceXML? = nil) async -> TVDevice? {
        let delegate = LocalTVTLSSessionDelegate(allowedHost: ipAddress, allowedPorts: [1926])
        let tlsConfig = URLSessionConfiguration.ephemeral
        tlsConfig.timeoutIntervalForRequest = 1.8
        let tlsSession = URLSession(configuration: tlsConfig, delegate: delegate, delegateQueue: nil)
        defer { tlsSession.invalidateAndCancel() }

        for (base, port) in [("http://\(ipAddress):1925", 1925), ("https://\(ipAddress):1926", 1926)] {
            guard let url = URL(string: "\(base)/6/system") else { continue }
            var req = URLRequest(url: url)
            req.timeoutInterval = 1.8
            if let (data, response) = try? await tlsSession.data(for: req),
               let http = response as? HTTPURLResponse,
               (200..<300).contains(http.statusCode),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let name = (json["name"] as? String) ?? ssdpXML?.friendlyName ?? "Philips TV"
                let model = (json["model"] as? String) ?? ssdpXML?.modelName ?? "JointSpace"
                return TVDevice(
                    brand: .philips,
                    tvUUID: ssdpXML?.udn,
                    name: name,
                    modelName: model,
                    ipAddress: ipAddress,
                    port: port,
                    osVersion: "Philips TV",
                    dialApplicationURL: ssdpXML?.applicationURL
                )
            }
        }
        return nil
    }

    private func probeGoogleCastOrDIAL(
        ipAddress: String,
        locationURL: String?,
        ssdpXML: UPnPDeviceXML? = nil
    ) async -> TVDevice? {
        // 1. Check Google TV / Android TV / Chromecast Cast endpoint (:8008/setup/eureka_info)
        if let castURL = URL(string: "http://\(ipAddress):8008/setup/eureka_info") {
            var req = URLRequest(url: castURL)
            req.timeoutInterval = 1.8
            if let (data, response) = try? await session.data(for: req),
               let http = response as? HTTPURLResponse,
               (200..<300).contains(http.statusCode),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let name = (json["name"] as? String) ?? ssdpXML?.friendlyName ?? "Google TV / Android TV"
                let mac = TVDevice.normalizeMAC(json["mac_address"] as? String)
                return TVDevice(
                    brand: .dial,
                    tvUUID: ssdpXML?.udn,
                    name: name,
                    modelName: "Google TV / DIAL",
                    ipAddress: ipAddress,
                    port: 8008,
                    macAddress: mac,
                    osVersion: "Android TV / Cast",
                    dialApplicationURL: ssdpXML?.applicationURL ?? "http://\(ipAddress):8008/apps/"
                )
            }
        }

        // 2. Check SSDP UPnP device XML + DIAL Application-URL
        if let ssdpXML, ssdpXML.applicationURL != nil || locationURL != nil {
            let manufacturer = ssdpXML.manufacturer?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let fallbackName = manufacturer.isEmpty ? "Smart TV (DIAL)" : "\(manufacturer) TV"
            return TVDevice(
                brand: .dial,
                tvUUID: ssdpXML.udn,
                name: ssdpXML.friendlyName ?? fallbackName,
                modelName: ssdpXML.modelName ?? "DIAL Smart TV",
                ipAddress: ipAddress,
                macAddress: nil,
                osVersion: "DIAL",
                dialApplicationURL: ssdpXML.applicationURL
            )
        }

        return nil
    }

    // MARK: - UPnP XML + DIAL Header Fetch

    private struct UPnPDeviceXML: Sendable {
        let friendlyName: String?
        let manufacturer: String?
        let modelName: String?
        let udn: String?
        let applicationURL: String?
    }

    private func fetchLocationMetadata(from locationURL: String?) async -> UPnPDeviceXML? {
        guard let locationURL, let url = URL(string: locationURL) else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 2.0
        guard let (data, response) = try? await session.data(for: req),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            return nil
        }

        let appURLHeader = http.value(forHTTPHeaderField: "Application-URL")
        let tags = SimpleTagXMLParser.parse(data: data, tags: [
            "friendlyName", "manufacturer", "modelName", "UDN"
        ])

        return UPnPDeviceXML(
            friendlyName: tags["friendlyName"],
            manufacturer: tags["manufacturer"],
            modelName: tags["modelName"],
            udn: tags["UDN"],
            applicationURL: appURLHeader
        )
    }

    // MARK: - TCP Port Reachability Helper

    private func isTCPPortOpen(ip: String, port: UInt16, timeout: Double) async -> Bool {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return false }
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(ip), port: nwPort)
        let connection = NWConnection(to: endpoint, using: .tcp)

        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await withCheckedContinuation { continuation in
                    final class ResumeOnce: @unchecked Sendable {
                        private let lock = NSLock()
                        private var didResume = false
                        private let cont: CheckedContinuation<Bool, Never>
                        init(_ cont: CheckedContinuation<Bool, Never>) { self.cont = cont }
                        func resume(_ value: Bool) {
                            lock.lock()
                            defer { lock.unlock() }
                            guard !didResume else { return }
                            didResume = true
                            cont.resume(returning: value)
                        }
                    }

                    let box = ResumeOnce(continuation)
                    connection.stateUpdateHandler = { state in
                        switch state {
                        case .ready:
                            connection.cancel()
                            box.resume(true)
                        case .failed, .cancelled:
                            box.resume(false)
                        default:
                            break
                        }
                    }
                    connection.start(queue: DispatchQueue(label: "com.samsungremote.tcpprobe.\(port)"))
                }
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(timeout))
                connection.cancel()
                return false
            }

            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    // MARK: - Bonjour mDNS Discovery (NWBrowser)

    private func discoverViaBonjour(timeoutSeconds: Double) async -> [String] {
        let serviceTypes = [
            "_samsungmsf._tcp",
            "_webostv._tcp",
            "_googlecast._tcp",
            "_androidtvremote2._tcp"
        ]

        var allIPs = Set<String>()
        await withTaskGroup(of: [String].self) { group in
            for serviceType in serviceTypes {
                group.addTask {
                    await Self.browseBonjourService(type: serviceType, timeoutSeconds: timeoutSeconds)
                }
            }
            for await ips in group {
                allIPs.formUnion(ips)
            }
        }
        return Array(allIPs)
    }

    private nonisolated static func browseBonjourService(type: String, timeoutSeconds: Double) async -> [String] {
        final class Collector: @unchecked Sendable {
            private let lock = NSLock()
            private var endpoints: [NWEndpoint] = []
            func add(_ endpoint: NWEndpoint) {
                lock.lock()
                endpoints.append(endpoint)
                lock.unlock()
            }
            func all() -> [NWEndpoint] {
                lock.lock()
                defer { lock.unlock() }
                return endpoints
            }
        }

        let collector = Collector()
        let browser = NWBrowser(for: .bonjour(type: type, domain: nil), using: .tcp)
        browser.browseResultsChangedHandler = { results, _ in
            for result in results {
                collector.add(result.endpoint)
            }
        }
        browser.start(queue: DispatchQueue(label: "com.samsungremote.mdns.\(type)"))

        try? await Task.sleep(for: .seconds(timeoutSeconds))
        browser.cancel()

        let endpoints = collector.all()
        guard !endpoints.isEmpty else { return [] }

        var resolvedIPs: [String] = []
        await withTaskGroup(of: String?.self) { group in
            for endpoint in endpoints {
                group.addTask {
                    await resolveIPv4(for: endpoint)
                }
            }
            for await ip in group {
                if let ip {
                    resolvedIPs.append(ip)
                }
            }
        }
        return resolvedIPs
    }

    private nonisolated static func resolveIPv4(for endpoint: NWEndpoint) async -> String? {
        let params = NWParameters.tcp
        params.requiredInterfaceType = .wifi
        let connection = NWConnection(to: endpoint, using: params)

        return await withTaskGroup(of: String?.self) { group in
            group.addTask {
                await withCheckedContinuation { continuation in
                    final class ResumeOnce: @unchecked Sendable {
                        private let lock = NSLock()
                        private var didResume = false
                        private let cont: CheckedContinuation<String?, Never>
                        init(_ cont: CheckedContinuation<String?, Never>) { self.cont = cont }
                        func resume(_ value: String?) {
                            lock.lock()
                            defer { lock.unlock() }
                            guard !didResume else { return }
                            didResume = true
                            cont.resume(returning: value)
                        }
                    }

                    let box = ResumeOnce(continuation)
                    connection.stateUpdateHandler = { state in
                        switch state {
                        case .ready:
                            if let remote = connection.currentPath?.remoteEndpoint,
                               case .hostPort(let host, _) = remote {
                                let rawHost = "\(host)"
                                    .components(separatedBy: "%")
                                    .first ?? "\(host)"
                                if TVDevice.isValidIPv4(rawHost) {
                                    connection.cancel()
                                    box.resume(rawHost)
                                    return
                                }
                            }
                            connection.cancel()
                            box.resume(nil)
                        case .failed, .cancelled:
                            box.resume(nil)
                        default:
                            break
                        }
                    }
                    connection.start(queue: DispatchQueue(label: "com.samsungremote.resolve"))
                }
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(1.5))
                connection.cancel()
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    // MARK: - SSDP Multicast (BSD UDP socket)

    private nonisolated static func performSSDPSearch(timeoutSeconds: Double) -> [SSDPCandidate] {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return [] }
        defer { Darwin.close(fd) }

        var reuse: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var ttl: UInt8 = 4
        _ = Darwin.setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, socklen_t(MemoryLayout<UInt8>.size))

        var rcvTimeout = timeval(tv_sec: 0, tv_usec: 250_000)
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &rcvTimeout, socklen_t(MemoryLayout<timeval>.size))

        var bindAddr = sockaddr_in()
        bindAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        bindAddr.sin_family = sa_family_t(AF_INET)
        bindAddr.sin_port = 0
        bindAddr.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)

        let bindResult = withUnsafePointer(to: &bindAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else { return [] }

        var multicastAddr = sockaddr_in()
        multicastAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        multicastAddr.sin_family = sa_family_t(AF_INET)
        multicastAddr.sin_port = UInt16(1900).bigEndian
        guard Darwin.inet_pton(AF_INET, "239.255.255.250", &multicastAddr.sin_addr) == 1 else {
            return []
        }

        let searchTargets = [
            "urn:samsung.com:device:RemoteControlReceiver:1",
            "urn:lge-com:service:webos-second-screen:1",
            "roku:ecp",
            "urn:schemas-sony-com:service:IRCC:1",
            "urn:schemas-sony-com:service:ScalarWebAPI:1",
            "urn:dial-multiscreen-org:service:dial:1",
            "upnp:rootdevice"
        ]

        for wave in 0..<2 {
            for target in searchTargets {
                let payload = [
                    "M-SEARCH * HTTP/1.1",
                    "HOST: 239.255.255.250:1900",
                    "MAN: \"ssdp:discover\"",
                    "MX: 2",
                    "ST: \(target)",
                    "USER-AGENT: iOS/TVRemote UPnP/1.1",
                    "",
                    ""
                ].joined(separator: "\r\n")

                if let data = payload.data(using: .utf8) {
                    data.withUnsafeBytes { rawBuf in
                        guard let base = rawBuf.baseAddress else { return }
                        _ = withUnsafePointer(to: &multicastAddr) { ptr in
                            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                                Darwin.sendto(
                                    fd,
                                    base,
                                    rawBuf.count,
                                    0,
                                    sockPtr,
                                    socklen_t(MemoryLayout<sockaddr_in>.size)
                                )
                            }
                        }
                    }
                }
            }
            if wave == 0 {
                usleep(70_000)
            }
        }

        var candidates: [SSDPCandidate] = []
        var buffer = [UInt8](repeating: 0, count: 4096)
        let bufferCapacity = buffer.count
        let deadline = ContinuousClock.now + .seconds(timeoutSeconds)

        while ContinuousClock.now < deadline {
            if Task.isCancelled { break }

            var senderAddr = sockaddr_in()
            var senderLen = socklen_t(MemoryLayout<sockaddr_in>.size)

            let bytesRead = withUnsafeMutablePointer(to: &senderAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.recvfrom(fd, &buffer, bufferCapacity, 0, sockPtr, &senderLen)
                }
            }

            guard bytesRead > 0 else { continue }

            let responseText = String(decoding: buffer.prefix(bytesRead), as: UTF8.self)
            let location = extractHeader("location", fromSSDPResponse: responseText)
            let server = extractHeader("server", fromSSDPResponse: responseText)
            let st = extractHeader("st", fromSSDPResponse: responseText)

            let resolvedIP: String?
            if let location,
               let url = URL(string: location),
               let host = url.host,
               TVDevice.isValidIPv4(host) {
                resolvedIP = host
            } else {
                resolvedIP = ipv4String(from: senderAddr.sin_addr)
            }

            guard let ip = resolvedIP else { continue }
            candidates.append(
                SSDPCandidate(
                    ip: ip,
                    locationURL: location,
                    serverHeader: server,
                    searchTarget: st
                )
            )
        }

        return candidates
    }

    private nonisolated static func extractHeader(_ name: String, fromSSDPResponse response: String) -> String? {
        let prefix = name.lowercased() + ":"
        for line in response.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.lowercased().hasPrefix(prefix) {
                let value = trimmed.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
                return value.isEmpty ? nil : value
            }
        }
        return nil
    }

    private nonisolated static func ipv4String(from addr: in_addr) -> String? {
        var mutableAddr = addr
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard Darwin.inet_ntop(AF_INET, &mutableAddr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else {
            return nil
        }
        return buffer.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return nil }
            let ip = String(cString: base)
            return TVDevice.isValidIPv4(ip) ? ip : nil
        }
    }
}

private final class SimpleTagXMLParser: NSObject, XMLParserDelegate {
    private let targetTags: Set<String>
    private var currentTag: String?
    private var currentValue: String = ""
    private var results: [String: String] = [:]

    init(tags: Set<String>) {
        self.targetTags = tags
    }

    static func parse(data: Data, tags: [String]) -> [String: String] {
        let delegate = SimpleTagXMLParser(tags: Set(tags))
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.results
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        if targetTags.contains(elementName) {
            currentTag = elementName
            currentValue = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if currentTag != nil {
            currentValue.append(string)
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        if let tag = currentTag, elementName == tag {
            let clean = currentValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty && results[tag] == nil {
                results[tag] = clean
            }
            currentTag = nil
            currentValue = ""
        }
    }
}
