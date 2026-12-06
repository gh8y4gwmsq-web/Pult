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

private struct DiscoveryCandidate: Hashable, Sendable {
    let ip: String
    let locationURL: String?
    let serverHeader: String?
    let searchTarget: String?
    let openPorts: Set<UInt16>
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
    private static let tvProbePorts: [UInt16] = [8001, 3001, 3000, 8060, 8008, 8009, 6466, 6467, 1925, 1926, 80]

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 2.4
        config.timeoutIntervalForResource = 3.2
        config.waitsForConnectivity = false
        self.session = URLSession(configuration: config)
    }

    /// Discovers ALL Smart TVs on the local Wi-Fi network using 3 parallel layers:
    /// 1. SSDP multicast (239.255.255.250:1900) across local interfaces
    /// 2. Bonjour mDNS browsing (_samsungmsf._tcp, _webostv._tcp, _googlecast._tcp, _androidtvremote2._tcp, _airplay._tcp)
    /// 3. Active /24 LAN TCP port sweep across Smart TV ports (works even if router blocks multicast/mDNS)
    func discoverTVs(timeoutSeconds: Double = 3.2) async -> [TVDevice] {
        async let ssdpTask = Task.detached(priority: .userInitiated) {
            Self.performSSDPSearch(timeoutSeconds: timeoutSeconds)
        }.value

        async let mdnsTask = BonjourTVScanner.discoverIPs(timeoutSeconds: min(timeoutSeconds, 2.4))

        async let subnetTask = performSubnetPortSweep(timeoutMs: 185)

        let (ssdpCandidates, mdnsIPs, subnetOpenPortsByIP) = await (ssdpTask, mdnsTask, subnetTask)

        var mergedByIP: [String: DiscoveryCandidate] = [:]

        for item in ssdpCandidates {
            if let existing = mergedByIP[item.ip] {
                mergedByIP[item.ip] = DiscoveryCandidate(
                    ip: item.ip,
                    locationURL: existing.locationURL ?? item.locationURL,
                    serverHeader: existing.serverHeader ?? item.serverHeader,
                    searchTarget: existing.searchTarget ?? item.searchTarget,
                    openPorts: existing.openPorts.union(item.openPorts)
                )
            } else {
                mergedByIP[item.ip] = item
            }
        }

        for ip in mdnsIPs {
            if let existing = mergedByIP[ip] {
                mergedByIP[ip] = existing
            } else {
                mergedByIP[ip] = DiscoveryCandidate(
                    ip: ip,
                    locationURL: nil,
                    serverHeader: nil,
                    searchTarget: nil,
                    openPorts: []
                )
            }
        }

        for (ip, openPorts) in subnetOpenPortsByIP {
            if let existing = mergedByIP[ip] {
                mergedByIP[ip] = DiscoveryCandidate(
                    ip: ip,
                    locationURL: existing.locationURL,
                    serverHeader: existing.serverHeader,
                    searchTarget: existing.searchTarget,
                    openPorts: existing.openPorts.union(openPorts)
                )
            } else {
                mergedByIP[ip] = DiscoveryCandidate(
                    ip: ip,
                    locationURL: nil,
                    serverHeader: nil,
                    searchTarget: nil,
                    openPorts: openPorts
                )
            }
        }

        guard !mergedByIP.isEmpty else { return [] }

        var found: [TVDevice] = []
        await withTaskGroup(of: TVDevice?.self) { group in
            for candidate in mergedByIP.values {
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
        return unique.sorted {
            if $0.name == $1.name {
                return $0.ipAddress < $1.ipAddress
            }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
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
                if let dev = await probeLGWebOS(ipAddress: cleanIP, ssdpXML: nil, knownOpenPorts: []) { return dev }
            case .yasin:
                if let dev = await probeYasin(ipAddress: cleanIP) { return dev }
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

        let openPorts = await Task.detached(priority: .userInitiated) {
            Self.probeOpenPortsPOSIX(ip: cleanIP, ports: Self.tvProbePorts, timeoutMs: 450)
        }.value

        let candidate = DiscoveryCandidate(
            ip: cleanIP,
            locationURL: nil,
            serverHeader: nil,
            searchTarget: nil,
            openPorts: openPorts
        )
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

    private func probeCandidate(_ candidate: DiscoveryCandidate) async -> TVDevice? {
        let ip = candidate.ip
        let openPorts = candidate.openPorts
        let hasSSDPOrMDNS = candidate.locationURL != nil || openPorts.isEmpty

        let locationXML = await fetchLocationMetadata(from: candidate.locationURL)

        // 1. Samsung Tizen (:8001)
        if openPorts.contains(8001) || hasSSDPOrMDNS {
            if let samsung = try? await fetchSamsungInfo(ipAddress: ip) {
                var updated = samsung
                updated.dialApplicationURL = locationXML?.applicationURL
                return updated
            }
        }

        // 2. Roku ECP (:8060)
        if openPorts.contains(8060) || hasSSDPOrMDNS {
            if let roku = await probeRoku(ipAddress: ip) {
                return roku
            }
        }

        // 3. LG webOS (ports 3001 / 3000 or SSDP hint)
        let hintedLG = (candidate.serverHeader?.localizedCaseInsensitiveContains("webos") == true) ||
            (candidate.searchTarget?.localizedCaseInsensitiveContains("lge-com") == true) ||
            (locationXML?.manufacturer?.localizedCaseInsensitiveContains("LG") == true)
        if openPorts.contains(3001) || openPorts.contains(3000) || hintedLG || hasSSDPOrMDNS {
            if let lg = await probeLGWebOS(
                ipAddress: ip,
                ssdpXML: locationXML,
                knownOpenPorts: openPorts,
                skipPortProbeIfHinted: hintedLG
            ) {
                return lg
            }
        }

        // 4. Sony Bravia (/sony/system on port 80)
        let hintedSony = (candidate.searchTarget?.localizedCaseInsensitiveContains("sony") == true) ||
            (locationXML?.manufacturer?.localizedCaseInsensitiveContains("Sony") == true)
        if openPorts.contains(80) || hintedSony || hasSSDPOrMDNS {
            if let sony = await probeSonyBravia(ipAddress: ip, psk: nil, ssdpXML: locationXML, hinted: hintedSony) {
                return sony
            }
        }

        // 5. Philips JointSpace (:1925 / :1926)
        if openPorts.contains(1925) || openPorts.contains(1926) || hasSSDPOrMDNS {
            if let philips = await probePhilips(ipAddress: ip, ssdpXML: locationXML) {
                return philips
            }
        }

        // 6. Google Cast / Android TV / Yasin / Universal DIAL (:8008, :8009, :6466, :6467 or SSDP Application-URL)
        if openPorts.contains(8008) || openPorts.contains(8009) || openPorts.contains(6466) || openPorts.contains(6467) ||
            locationXML?.applicationURL != nil || candidate.locationURL != nil {
            if let dial = await probeGoogleCastOrDIAL(
                ipAddress: ip,
                locationURL: candidate.locationURL,
                ssdpXML: locationXML,
                knownOpenPorts: openPorts
            ) {
                return dial
            }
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
        request.timeoutInterval = 2.0
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let decoded = try? JSONDecoder().decode(SamsungRESTInfoResponse.self, from: data) else {
            throw DiscoveryError.invalidResponse
        }

        let rawName = decoded.device?.name ?? decoded.name ?? "Samsung Smart TV"
        let cleanedName = TVDevice.decodeHTMLEntities(
            rawName.replacingOccurrences(of: "[TV] ", with: "")
        )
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
        knownOpenPorts: Set<UInt16>,
        skipPortProbeIfHinted: Bool = false
    ) async -> TVDevice? {
        var port3001Open = knownOpenPorts.contains(3001)
        var port3000Open = knownOpenPorts.contains(3000)

        if !port3001Open && !port3000Open && !skipPortProbeIfHinted {
            let probed = await Task.detached(priority: .userInitiated) {
                Self.probeOpenPortsPOSIX(ip: ipAddress, ports: [3001, 3000], timeoutMs: 450)
            }.value
            port3001Open = probed.contains(3001)
            port3000Open = probed.contains(3000)
        }

        guard port3001Open || port3000Open || skipPortProbeIfHinted else {
            return nil
        }

        let isYasin = Self.isYasinFingerprint(ssdpXML?.friendlyName, ssdpXML?.manufacturer, ssdpXML?.modelName)
        let name = ssdpXML?.friendlyName ?? (isYasin ? "Yasin webOS TV" : "LG webOS TV")
        let model = ssdpXML?.modelName ?? (isYasin ? "Yasin Smart TV" : "webOS Smart TV")

        return TVDevice(
            brand: isYasin ? .yasin : .lg,
            tvUUID: ssdpXML?.udn,
            name: name,
            modelName: model,
            ipAddress: ipAddress,
            port: port3001Open ? 3001 : 3000,
            osVersion: isYasin ? "Yasin webOS" : "webOS",
            dialApplicationURL: ssdpXML?.applicationURL
        )
    }

    private func probeRoku(ipAddress: String) async -> TVDevice? {
        guard let url = URL(string: "http://\(ipAddress):8060/query/device-info") else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 1.8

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
        req.timeoutInterval = 1.5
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

        // Verify JSON-RPC payload looks like a Bravia response when unauthenticated/200
        var model = ssdpXML?.modelName ?? "BRAVIA"
        var verifiedBravia = (http.statusCode == 401 || http.statusCode == 403)
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let result = json["result"] as? [[String: Any]],
           let first = result.first {
            verifiedBravia = true
            if let parsedModel = first["modelName"] as? String, !parsedModel.isEmpty {
                model = parsedModel
            }
        }
        guard verifiedBravia || hinted else { return nil }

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
        tlsConfig.timeoutIntervalForRequest = 1.6
        let tlsSession = URLSession(configuration: tlsConfig, delegate: delegate, delegateQueue: nil)
        defer { tlsSession.invalidateAndCancel() }

        for (base, port) in [("http://\(ipAddress):1925", 1925), ("https://\(ipAddress):1926", 1926)] {
            guard let url = URL(string: "\(base)/6/system") else { continue }
            var req = URLRequest(url: url)
            req.timeoutInterval = 1.6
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

    private func probeYasin(ipAddress: String) async -> TVDevice? {
        let probed = await Task.detached(priority: .userInitiated) {
            Self.probeOpenPortsPOSIX(ip: ipAddress, ports: [8008, 8009, 6466, 3001, 3000, 8080], timeoutMs: 450)
        }.value

        if let eureka = await probeGoogleCastOrDIAL(
            ipAddress: ipAddress,
            locationURL: nil,
            ssdpXML: nil,
            knownOpenPorts: probed,
            forceYasinBrand: true
        ) {
            return eureka
        }

        if probed.contains(3001) || probed.contains(3000) {
            return TVDevice(
                brand: .yasin,
                name: "Yasin Smart TV",
                modelName: "Yasin webOS",
                ipAddress: ipAddress,
                port: probed.contains(3001) ? 3001 : 3000,
                osVersion: "Yasin webOS"
            )
        }

        if probed.contains(8009) || probed.contains(6466) || probed.contains(8080) {
            return TVDevice(
                brand: .yasin,
                name: "Yasin Android TV",
                modelName: "Yasin Smart TV",
                ipAddress: ipAddress,
                port: probed.contains(8009) ? 8009 : (probed.contains(6466) ? 6466 : 8080),
                osVersion: "Yasin Android TV",
                dialApplicationURL: "http://\(ipAddress):8008/apps/"
            )
        }

        return nil
    }

    private func probeGoogleCastOrDIAL(
        ipAddress: String,
        locationURL: String?,
        ssdpXML: UPnPDeviceXML? = nil,
        knownOpenPorts: Set<UInt16> = [],
        forceYasinBrand: Bool = false
    ) async -> TVDevice? {
        if let castURL = URL(string: "http://\(ipAddress):8008/setup/eureka_info") {
            var req = URLRequest(url: castURL)
            req.timeoutInterval = 1.6
            if let (data, response) = try? await session.data(for: req),
               let http = response as? HTTPURLResponse,
               (200..<300).contains(http.statusCode),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let rawName = json["name"] as? String
                let rawMfg = json["manufacturer"] as? String
                let rawModel = json["model_name"] as? String
                let isYasin = forceYasinBrand || Self.isYasinFingerprint(
                    rawName, rawMfg, rawModel,
                    ssdpXML?.friendlyName, ssdpXML?.manufacturer, ssdpXML?.modelName
                )
                let name = rawName ?? ssdpXML?.friendlyName ?? (isYasin ? "Yasin Android TV" : "Google TV / Android TV")
                let mac = TVDevice.normalizeMAC(json["mac_address"] as? String)
                let remoteV2Open = knownOpenPorts.contains(6466) || knownOpenPorts.contains(6467)
                return TVDevice(
                    brand: isYasin ? .yasin : .dial,
                    tvUUID: ssdpXML?.udn,
                    name: name,
                    modelName: isYasin ? (rawModel ?? "Yasin Smart TV") : (rawModel ?? "Google TV / DIAL"),
                    ipAddress: ipAddress,
                    port: remoteV2Open ? 6466 : 8008,
                    macAddress: mac,
                    osVersion: isYasin ? "Yasin Android TV" : (remoteV2Open ? "Android TV Remote v2" : "Android TV / Cast"),
                    dialApplicationURL: ssdpXML?.applicationURL ?? "http://\(ipAddress):8008/apps/"
                )
            }
        }

        let isYasinXML = forceYasinBrand || Self.isYasinFingerprint(
            ssdpXML?.friendlyName, ssdpXML?.manufacturer, ssdpXML?.modelName
        )

        if let ssdpXML, ssdpXML.applicationURL != nil {
            let manufacturer = ssdpXML.manufacturer?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let fallbackName = isYasinXML
                ? "Yasin Smart TV"
                : (manufacturer.isEmpty ? "Smart TV (DIAL)" : "\(manufacturer) TV")
            return TVDevice(
                brand: isYasinXML ? .yasin : .dial,
                tvUUID: ssdpXML.udn,
                name: ssdpXML.friendlyName ?? fallbackName,
                modelName: ssdpXML.modelName ?? (isYasinXML ? "Yasin Smart TV" : "DIAL Smart TV"),
                ipAddress: ipAddress,
                macAddress: nil,
                osVersion: isYasinXML ? "Yasin DIAL" : "DIAL",
                dialApplicationURL: ssdpXML.applicationURL
            )
        }

        if locationURL != nil, let ssdpXML {
            let mfg = ssdpXML.manufacturer?.lowercased() ?? ""
            if isYasinXML || mfg.contains("hisense") || mfg.contains("tcl") || mfg.contains("panasonic") ||
                mfg.contains("vizio") || mfg.contains("sharp") || mfg.contains("xiaomi") ||
                mfg.contains("google") || mfg.contains("toshiba") || mfg.contains("haier") {
                return TVDevice(
                    brand: isYasinXML ? .yasin : .dial,
                    tvUUID: ssdpXML.udn,
                    name: ssdpXML.friendlyName ?? "\(ssdpXML.manufacturer ?? "Smart") TV",
                    modelName: ssdpXML.modelName ?? "Smart TV",
                    ipAddress: ipAddress,
                    macAddress: nil,
                    osVersion: isYasinXML ? "Yasin Smart TV" : "UPnP / DIAL",
                    dialApplicationURL: ssdpXML.applicationURL
                )
            }
        }

        if knownOpenPorts.contains(6466) || knownOpenPorts.contains(6467) {
            return TVDevice(
                brand: forceYasinBrand ? .yasin : .dial,
                name: forceYasinBrand ? "Yasin Android TV" : "Android TV",
                modelName: forceYasinBrand ? "Yasin Smart TV" : "Android TV",
                ipAddress: ipAddress,
                port: 6466,
                osVersion: "Android TV Remote v2",
                dialApplicationURL: "http://\(ipAddress):8008/apps/"
            )
        }

        return nil
    }

    private nonisolated static func isYasinFingerprint(_ values: String?...) -> Bool {
        values.contains { value in
            guard let value else { return false }
            return value.localizedCaseInsensitiveContains("yasin")
        }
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
        req.timeoutInterval = 1.8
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

    // MARK: - Active /24 Wi-Fi Subnet Sweep (POSIX Non-Blocking Multi-Port Probe)

    private func performSubnetPortSweep(timeoutMs: Int32) async -> [String: Set<UInt16>] {
        let hosts = Self.localWiFiSubnetHostIPs()
        guard !hosts.isEmpty else { return [:] }

        let ports = Self.tvProbePorts
        var openByIP: [String: Set<UInt16>] = [:]
        let batchSize = 24

        var index = 0
        while index < hosts.count {
            let end = min(index + batchSize, hosts.count)
            let chunk = Array(hosts[index..<end])
            index = end

            await withTaskGroup(of: (String, Set<UInt16>).self) { group in
                for ip in chunk {
                    group.addTask {
                        let openPorts = Self.probeOpenPortsPOSIX(ip: ip, ports: ports, timeoutMs: timeoutMs)
                        return (ip, openPorts)
                    }
                }
                for await (ip, openPorts) in group where !openPorts.isEmpty {
                    openByIP[ip] = openPorts
                }
            }
        }

        return openByIP
    }

    /// Simultaneously checks multiple TCP ports on one IP using non-blocking BSD sockets + a single poll() pass.
    private nonisolated static func probeOpenPortsPOSIX(ip: String, ports: [UInt16], timeoutMs: Int32) -> Set<UInt16> {
        guard !ports.isEmpty else { return [] }

        var targetInAddr = in_addr()
        guard Darwin.inet_pton(AF_INET, ip, &targetInAddr) == 1 else { return [] }

        var sockets: [Int32] = []
        var activePorts: [UInt16] = []
        sockets.reserveCapacity(ports.count)
        activePorts.reserveCapacity(ports.count)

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

        var pollFds: [pollfd] = sockets.map { pollfd(fd: $0, events: Int16(POLLOUT), revents: 0) }
        var remainingMs = timeoutMs
        var unresolved = sockets.count

        while remainingMs > 0 && unresolved > 0 {
            if Task.isCancelled { break }
            let startTick = DispatchTime.now().uptimeNanoseconds
            let count = pollFds.withUnsafeMutableBufferPointer { buf -> Int32 in
                guard let base = buf.baseAddress else { return -1 }
                return Darwin.poll(base, nfds_t(buf.count), min(remainingMs, 60))
            }

            let elapsedMs = Int32((DispatchTime.now().uptimeNanoseconds - startTick) / 1_000_000)
            remainingMs -= max(elapsedMs, 15)

            guard count > 0 else {
                if count < 0 && errno != EINTR { break }
                continue
            }

            for i in 0..<pollFds.count where pollFds[i].fd >= 0 && pollFds[i].revents != 0 {
                var sockErr: Int32 = 0
                var len = socklen_t(MemoryLayout<Int32>.size)
                let gs = Darwin.getsockopt(pollFds[i].fd, SOL_SOCKET, SO_ERROR, &sockErr, &len)
                if gs == 0 && sockErr == 0 && (pollFds[i].revents & Int16(POLLOUT)) != 0 {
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

    private nonisolated static func localWiFiIPv4Addresses() -> [(name: String, ip: in_addr)] {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard Darwin.getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else {
            return []
        }
        defer { Darwin.freeifaddrs(first) }

        var results: [(String, in_addr)] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first

        while let ifa = cursor?.pointee {
            defer { cursor = ifa.ifa_next }

            guard let sa = ifa.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            let flags = Int32(ifa.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            guard isUp && !isLoopback else { continue }

            let name = String(cString: ifa.ifa_name)
            var sin = sockaddr_in()
            let copySize = min(Int(sa.pointee.sa_len), MemoryLayout<sockaddr_in>.size)
            memcpy(&sin, sa, copySize)

            guard let ipStr = ipv4String(from: sin.sin_addr), isPrivateLANIP(ipStr) else {
                continue
            }

            if name == "en0" {
                results.insert((name, sin.sin_addr), at: 0)
            } else {
                results.append((name, sin.sin_addr))
            }
        }
        return results
    }

    private nonisolated static func localWiFiSubnetHostIPs() -> [String] {
        let interfaces = localWiFiIPv4Addresses()
        guard let primary = interfaces.first,
              let localIP = ipv4String(from: primary.ip) else {
            return []
        }

        let octets = localIP.split(separator: ".")
        guard octets.count == 4, let ownHost = Int(octets[3]) else { return [] }
        let prefix = "\(octets[0]).\(octets[1]).\(octets[2])"

        var hosts: [String] = []
        hosts.reserveCapacity(253)
        for last in 2...254 where last != ownHost {
            hosts.append("\(prefix).\(last)")
        }
        if ownHost != 1 {
            hosts.append("\(prefix).1")
        }
        return hosts
    }

    private nonisolated static func isPrivateLANIP(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        if parts[0] == 10 { return true }
        if parts[0] == 192 && parts[1] == 168 { return true }
        if parts[0] == 172 && (16...31).contains(parts[1]) { return true }
        return false
    }

    // MARK: - SSDP Multicast (BSD UDP socket across active LAN interfaces)

    private nonisolated static func performSSDPSearch(timeoutSeconds: Double) -> [DiscoveryCandidate] {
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
            "ssdp:all",
            "upnp:rootdevice",
            "urn:samsung.com:device:RemoteControlReceiver:1",
            "urn:lge-com:service:webos-second-screen:1",
            "roku:ecp",
            "urn:schemas-sony-com:service:IRCC:1",
            "urn:schemas-sony-com:service:ScalarWebAPI:1",
            "urn:dial-multiscreen-org:service:dial:1"
        ]

        var interfaceAddrs = localWiFiIPv4Addresses().map(\.ip)
        if interfaceAddrs.isEmpty {
            interfaceAddrs = [in_addr(s_addr: INADDR_ANY.bigEndian)]
        }

        for wave in 0..<2 {
            for ifAddr in interfaceAddrs {
                var mutableIfAddr = ifAddr
                _ = Darwin.setsockopt(
                    fd,
                    IPPROTO_IP,
                    IP_MULTICAST_IF,
                    &mutableIfAddr,
                    socklen_t(MemoryLayout<in_addr>.size)
                )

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
            }
            if wave == 0 {
                usleep(70_000)
            }
        }

        var candidates: [DiscoveryCandidate] = []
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
                DiscoveryCandidate(
                    ip: ip,
                    locationURL: location,
                    serverHeader: server,
                    searchTarget: st,
                    openPorts: []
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

// MARK: - Swift 6 Queue-Confined Bonjour mDNS Scanner

private final class BonjourTVScanner: @unchecked Sendable {
    private static let serviceTypes = [
        "_samsungmsf._tcp",
        "_webostv._tcp",
        "_googlecast._tcp",
        "_androidtvremote2._tcp",
        "_airplay._tcp"
    ]

    private let queue = DispatchQueue(label: "com.samsungremote.mdns.scanner", qos: .userInitiated)
    private var browsers: [NWBrowser] = []
    private var activeConnections: [UUID: NWConnection] = [:]
    private var resolvedIPs = Set<String>()
    private var seenEndpoints = Set<NWEndpoint>()
    private var completion: (@Sendable ([String]) -> Void)?
    private var didFinish = false

    static func discoverIPs(timeoutSeconds: Double) async -> [String] {
        await withCheckedContinuation { continuation in
            let scanner = BonjourTVScanner()
            scanner.start(timeoutSeconds: timeoutSeconds) { ips in
                continuation.resume(returning: ips)
            }
        }
    }

    private func start(timeoutSeconds: Double, completion: @escaping @Sendable ([String]) -> Void) {
        queue.async { [weak self] in
            guard let self else {
                completion([])
                return
            }
            self.completion = completion

            for serviceType in Self.serviceTypes {
                let browser = NWBrowser(for: .bonjour(type: serviceType, domain: nil), using: .tcp)
                browser.browseResultsChangedHandler = { [weak self] results, _ in
                    self?.handleResults(results)
                }
                browser.start(queue: self.queue)
                self.browsers.append(browser)
            }

            self.queue.asyncAfter(deadline: .now() + timeoutSeconds) { [weak self] in
                self?.finish()
            }
        }
    }

    private func handleResults(_ results: Set<NWBrowser.Result>) {
        guard !didFinish else { return }
        for result in results {
            let endpoint = result.endpoint
            guard seenEndpoints.insert(endpoint).inserted else { continue }
            resolveEndpoint(endpoint)
        }
    }

    private func resolveEndpoint(_ endpoint: NWEndpoint) {
        let connID = UUID()
        let params = NWParameters.tcp
        params.requiredInterfaceType = .wifi
        let connection = NWConnection(to: endpoint, using: params)
        activeConnections[connID] = connection

        connection.stateUpdateHandler = { [weak self] state in
            self?.handleConnectionState(connID: connID, state: state)
        }
        connection.start(queue: queue)
    }

    private func handleConnectionState(connID: UUID, state: NWConnection.State) {
        guard let connection = activeConnections[connID] else { return }
        switch state {
        case .ready:
            if let remote = connection.currentPath?.remoteEndpoint,
               case .hostPort(let host, _) = remote {
                let rawHost = "\(host)"
                    .components(separatedBy: "%")
                    .first ?? "\(host)"
                if TVDevice.isValidIPv4(rawHost) {
                    resolvedIPs.insert(rawHost)
                }
            }
            connection.cancel()
            activeConnections.removeValue(forKey: connID)
        case .failed, .cancelled:
            activeConnections.removeValue(forKey: connID)
        default:
            break
        }
    }

    private func finish() {
        guard !didFinish else { return }
        didFinish = true

        for browser in browsers {
            browser.cancel()
        }
        browsers.removeAll()

        for conn in activeConnections.values {
            conn.cancel()
        }
        activeConnections.removeAll()

        let ips = Array(resolvedIPs)
        let callback = completion
        completion = nil
        callback?(ips)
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
