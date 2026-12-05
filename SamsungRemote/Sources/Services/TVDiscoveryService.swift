import Darwin
import Foundation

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
            return "Телевизор \(ip) не отвечает на порту 8001. Убедитесь, что ТВ включён и в той же сети Wi-Fi."
        case .invalidResponse:
            return "Устройство ответило в неожиданном формате (не Samsung Smart TV API v2)."
        case .socketCreationFailed(let code):
            return "Не удалось открыть UDP-сокет для поиска SSDP (код \(code))."
        }
    }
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
        let powerState: String?

        enum CodingKeys: String, CodingKey {
            case type
            case name
            case modelName
            case wifiMac
            case mac
            case id
            case os
            case powerState = "PowerState"
        }
    }

    let id: String?
    let name: String?
    let device: DevicePayload?
}

private final class LocalRESTTLSSessionDelegate: NSObject, URLSessionDelegate, Sendable {
    private let allowedHost: String

    init(allowedHost: String) {
        self.allowedHost = allowedHost
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let space = challenge.protectionSpace
        if space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           space.host == allowedHost,
           space.port == 8002,
           let trust = space.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }
        completionHandler(.performDefaultHandling, nil)
    }
}

actor TVDiscoveryService {
    private let session: URLSession

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 3.0
        config.timeoutIntervalForResource = 4.0
        config.waitsForConnectivity = false
        self.session = URLSession(configuration: config)
    }

    /// Discovers Samsung Smart TVs on the local Wi-Fi network via SSDP multicast (239.255.255.250:1900)
    /// and enriches each candidate using GET http://<TV_IP>:8001/api/v2/.
    func discoverTVs(timeoutSeconds: Double = 3.0) async -> [TVDevice] {
        let candidateIPs = await Task.detached(priority: .userInitiated) {
            Self.performSSDPSearch(timeoutSeconds: timeoutSeconds)
        }.value

        guard !candidateIPs.isEmpty else { return [] }

        var found: [TVDevice] = []
        await withTaskGroup(of: TVDevice?.self) { group in
            for ip in candidateIPs {
                group.addTask { [weak self] in
                    guard let self else { return nil }
                    return try? await self.fetchDeviceInfo(ipAddress: ip)
                }
            }
            for await device in group {
                if let device {
                    found.append(device)
                }
            }
        }

        // Deduplicate by TV UUID or IP address.
        var seenKeys = Set<String>()
        let unique = found.filter { device in
            let key = device.tvUUID ?? device.ipAddress
            return seenKeys.insert(key).inserted
        }
        return unique.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Queries Samsung Tizen REST API v2 (port 8001) to retrieve TV name, model (e.g. UE55DU8000UXCE), and MAC address.
    func fetchDeviceInfo(ipAddress: String) async throws -> TVDevice {
        let cleanIP = ipAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard TVDevice.isValidIPv4(cleanIP) else {
            throw DiscoveryError.invalidIPAddress
        }

        guard let url = URL(string: "http://\(cleanIP):8001/api/v2/") else {
            throw DiscoveryError.invalidIPAddress
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 3.0
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw DiscoveryError.unreachable(cleanIP)
        }

        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw DiscoveryError.invalidResponse
        }

        guard let decoded = try? JSONDecoder().decode(SamsungRESTInfoResponse.self, from: data) else {
            throw DiscoveryError.invalidResponse
        }

        let rawName = decoded.device?.name ?? decoded.name ?? "Samsung Smart TV"
        let cleanedName = rawName
            .replacingOccurrences(of: "[TV] ", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let model = decoded.device?.modelName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let mac = TVDevice.normalizeMAC(decoded.device?.wifiMac ?? decoded.device?.mac)
        let uuid = decoded.device?.id ?? decoded.id
        let os = decoded.device?.os ?? "Tizen"

        return TVDevice(
            tvUUID: uuid,
            name: cleanedName.isEmpty ? "Samsung Smart TV" : cleanedName,
            modelName: (model?.isEmpty == false) ? model! : "Samsung Tizen TV",
            ipAddress: cleanIP,
            macAddress: mac,
            osVersion: os
        )
    }

    /// REST app launcher trying HTTPS (port 8002) and HTTP (port 8001):
    /// POST https://<TV_IP>:8002/api/v2/applications/<appId>
    /// POST http://<TV_IP>:8001/api/v2/applications/<appId>
    func launchAppViaREST(ipAddress: String, appId: String) async -> Bool {
        let cleanIP = ipAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let encodedAppId = appId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else {
            return false
        }

        // 1. Try HTTPS :8002 first (preferred on newer Tizen 7/8 firmware)
        if let httpsURL = URL(string: "https://\(cleanIP):8002/api/v2/applications/\(encodedAppId)") {
            let tlsDelegate = LocalRESTTLSSessionDelegate(allowedHost: cleanIP)
            let tlsConfig = URLSessionConfiguration.ephemeral
            tlsConfig.timeoutIntervalForRequest = 3.0
            let tlsSession = URLSession(configuration: tlsConfig, delegate: tlsDelegate, delegateQueue: nil)
            defer { tlsSession.invalidateAndCancel() }

            var request = URLRequest(url: httpsURL)
            request.httpMethod = "POST"
            request.timeoutInterval = 3.0
            request.setValue("0", forHTTPHeaderField: "Content-Length")

            if let (_, response) = try? await tlsSession.data(for: request),
               let http = response as? HTTPURLResponse,
               (200..<300).contains(http.statusCode) {
                return true
            }
        }

        // 2. Fallback to HTTP :8001
        if let httpURL = URL(string: "http://\(cleanIP):8001/api/v2/applications/\(encodedAppId)") {
            var request = URLRequest(url: httpURL)
            request.httpMethod = "POST"
            request.timeoutInterval = 3.0
            request.setValue("0", forHTTPHeaderField: "Content-Length")

            if let (_, response) = try? await session.data(for: request),
               let http = response as? HTTPURLResponse,
               (200..<300).contains(http.statusCode) {
                return true
            }
        }

        return false
    }

    // MARK: - SSDP Multicast (BSD UDP socket)

    private nonisolated static func performSSDPSearch(timeoutSeconds: Double) -> [String] {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return [] }
        defer { Darwin.close(fd) }

        var reuse: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var ttl: UInt8 = 4
        _ = Darwin.setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, socklen_t(MemoryLayout<UInt8>.size))

        var rcvTimeout = timeval(tv_sec: 0, tv_usec: 300_000)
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
            "urn:dial-multiscreen-org:service:dial:1",
            "upnp:rootdevice"
        ]

        // Send two quick waves to minimize UDP packet loss on Wi-Fi.
        for wave in 0..<2 {
            for target in searchTargets {
                let payload = [
                    "M-SEARCH * HTTP/1.1",
                    "HOST: 239.255.255.250:1900",
                    "MAN: \"ssdp:discover\"",
                    "MX: 2",
                    "ST: \(target)",
                    "USER-AGENT: iOS/SamsungRemote UPnP/1.1",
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
                usleep(80_000)
            }
        }

        var candidates = Set<String>()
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
            let upper = responseText.uppercased()
            let looksLikeSamsung =
                upper.contains("SAMSUNG") ||
                upper.contains("TIZEN") ||
                upper.contains("REMOTECONTROLRECEIVER") ||
                upper.contains(":9197/") ||
                upper.contains(":8001/") ||
                upper.contains(":7678/") ||
                upper.contains("DIAL")

            guard looksLikeSamsung else { continue }

            if let locationIP = extractHostIP(fromSSDPResponse: responseText) {
                candidates.insert(locationIP)
            } else if let senderIP = ipv4String(from: senderAddr.sin_addr) {
                candidates.insert(senderIP)
            }
        }

        return Array(candidates)
    }

    private nonisolated static func extractHostIP(fromSSDPResponse response: String) -> String? {
        for line in response.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.lowercased().hasPrefix("location:") {
                let rawURL = trimmed.dropFirst("location:".count).trimmingCharacters(in: .whitespaces)
                if let url = URL(string: rawURL), let host = url.host, TVDevice.isValidIPv4(host) {
                    return host
                }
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
