import Foundation

enum TVBrand: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case samsung
    case lg
    case yasin
    case roku
    case sony
    case philips
    case dial

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .samsung: return "Samsung"
        case .lg: return "LG webOS"
        case .yasin: return "Yasin"
        case .roku: return "Roku TV"
        case .sony: return "Sony Bravia"
        case .philips: return "Philips"
        case .dial: return "Android TV / DIAL"
        }
    }

    var shortBadge: String {
        switch self {
        case .samsung: return "Samsung"
        case .lg: return "LG"
        case .yasin: return "Yasin"
        case .roku: return "Roku"
        case .sony: return "Sony"
        case .philips: return "Philips"
        case .dial: return "Android/DIAL"
        }
    }

    var systemIcon: String {
        switch self {
        case .samsung, .lg, .yasin, .sony, .philips:
            return "tv"
        case .roku:
            return "tv.inset.filled"
        case .dial:
            return "dot.radiowaves.left.and.right"
        }
    }

    var supportsFullRemoteKeys: Bool {
        true
    }

    var supportsDirectKeyboard: Bool {
        switch self {
        case .samsung, .lg, .yasin, .roku, .dial:
            return true
        case .sony, .philips:
            return false
        }
    }
}

struct TVDevice: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var brand: TVBrand
    var tvUUID: String?
    var name: String
    var modelName: String
    var ipAddress: String
    var port: Int?
    var macAddress: String?
    var osVersion: String?
    var dialApplicationURL: String?
    var psk: String?
    var lastConnectedAt: Date?

    enum CodingKeys: String, CodingKey {
        case id
        case brand
        case tvUUID
        case name
        case modelName
        case ipAddress
        case port
        case macAddress
        case osVersion
        case dialApplicationURL
        case psk
        case lastConnectedAt
    }

    init(
        id: UUID = UUID(),
        brand: TVBrand = .samsung,
        tvUUID: String? = nil,
        name: String,
        modelName: String = "Smart TV",
        ipAddress: String,
        port: Int? = nil,
        macAddress: String? = nil,
        osVersion: String? = nil,
        dialApplicationURL: String? = nil,
        psk: String? = nil,
        lastConnectedAt: Date? = nil
    ) {
        self.id = id
        self.brand = brand
        self.tvUUID = tvUUID
        self.name = Self.decodeHTMLEntities(name)
        self.modelName = Self.decodeHTMLEntities(modelName)
        self.ipAddress = ipAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        self.port = port
        self.macAddress = Self.normalizeMAC(macAddress)
        self.osVersion = osVersion
        self.dialApplicationURL = dialApplicationURL
        self.psk = psk
        self.lastConnectedAt = lastConnectedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(UUID.self, forKey: .id)
        self.brand = try container.decodeIfPresent(TVBrand.self, forKey: .brand) ?? .samsung
        self.tvUUID = try container.decodeIfPresent(String.self, forKey: .tvUUID)
        let rawName = try container.decode(String.self, forKey: .name)
        self.name = Self.decodeHTMLEntities(rawName)
        let rawModel = try container.decodeIfPresent(String.self, forKey: .modelName) ?? "Smart TV"
        self.modelName = Self.decodeHTMLEntities(rawModel)
        self.ipAddress = try container.decode(String.self, forKey: .ipAddress)
        self.port = try container.decodeIfPresent(Int.self, forKey: .port)
        self.macAddress = Self.normalizeMAC(try container.decodeIfPresent(String.self, forKey: .macAddress))
        self.osVersion = try container.decodeIfPresent(String.self, forKey: .osVersion)
        self.dialApplicationURL = try container.decodeIfPresent(String.self, forKey: .dialApplicationURL)
        self.psk = try container.decodeIfPresent(String.self, forKey: .psk)
        self.lastConnectedAt = try container.decodeIfPresent(Date.self, forKey: .lastConnectedAt)
    }

    var displaySubtitle: String {
        let cleanModel = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanModel.isEmpty {
            return "\(brand.shortBadge) • \(cleanModel) • \(ipAddress)"
        }
        return "\(brand.shortBadge) • \(ipAddress)"
    }

    var hasValidMAC: Bool {
        guard let mac = macAddress else { return false }
        return Self.parseMACBytes(mac) != nil
    }

    static func decodeHTMLEntities(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#34;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func normalizeMAC(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let hexOnly = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
            .filter { $0.isHexDigit }
        guard hexOnly.count == 12 else { return nil }
        var pairs: [String] = []
        pairs.reserveCapacity(6)
        var index = hexOnly.startIndex
        for _ in 0..<6 {
            let next = hexOnly.index(index, offsetBy: 2)
            pairs.append(String(hexOnly[index..<next]))
            index = next
        }
        return pairs.joined(separator: ":")
    }

    static func parseMACBytes(_ mac: String) -> [UInt8]? {
        guard let normalized = normalizeMAC(mac) else { return nil }
        let parts = normalized.split(separator: ":")
        guard parts.count == 6 else { return nil }
        let bytes = parts.compactMap { UInt8($0, radix: 16) }
        return bytes.count == 6 ? bytes : nil
    }

    static func isValidIPv4(_ ip: String) -> Bool {
        let trimmed = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        let octets = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4 else { return false }
        return octets.allSatisfy { part in
            guard !part.isEmpty, part.count <= 3, let value = Int(part) else { return false }
            return value >= 0 && value <= 255
        }
    }
}

enum ConnectionStatus: Equatable, Sendable {
    case disconnected
    case connecting
    case awaitingApproval
    case connected
    case reconnecting(attempt: Int)
    case unauthorized
    case wakingUp

    var title: String {
        switch self {
        case .disconnected:
            return "Не подключено"
        case .connecting:
            return "Подключение…"
        case .awaitingApproval:
            return "Подтвердите на ТВ"
        case .connected:
            return "Подключено"
        case .reconnecting(let attempt):
            return "Переподключение (\(attempt))…"
        case .unauthorized:
            return "Доступ отклонён"
        case .wakingUp:
            return "Включение ТВ (WoL)…"
        }
    }

    var isOnline: Bool {
        self == .connected
    }

    var isBusy: Bool {
        switch self {
        case .connecting, .awaitingApproval, .reconnecting, .wakingUp:
            return true
        default:
            return false
        }
    }
}

enum NavigationInputMode: String, CaseIterable, Sendable {
    case dpad
    case trackpad

    var title: String {
        switch self {
        case .dpad: return "Кнопки"
        case .trackpad: return "Трекпад"
        }
    }

    var iconName: String {
        switch self {
        case .dpad: return "dpad"
        case .trackpad: return "hand.point.up.left"
        }
    }
}

enum KeyboardInputMode: String, CaseIterable, Sendable {
    case direct
    case commands

    var title: String {
        switch self {
        case .direct: return "Текст"
        case .commands: return "Клавиши"
        }
    }
}

struct StatusBanner: Identifiable, Equatable, Sendable {
    enum Tone: Sendable {
        case info
        case success
        case warning
        case error
    }

    let id = UUID()
    let message: String
    let tone: Tone
}
