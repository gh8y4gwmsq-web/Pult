import Foundation

struct TVDevice: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var tvUUID: String?
    var name: String
    var modelName: String
    var ipAddress: String
    var macAddress: String?
    var osVersion: String?
    var lastConnectedAt: Date?

    init(
        id: UUID = UUID(),
        tvUUID: String? = nil,
        name: String,
        modelName: String = "UE55DU8000UXCE",
        ipAddress: String,
        macAddress: String? = nil,
        osVersion: String? = "Tizen",
        lastConnectedAt: Date? = nil
    ) {
        self.id = id
        self.tvUUID = tvUUID
        self.name = name
        self.modelName = modelName
        self.ipAddress = ipAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        self.macAddress = Self.normalizeMAC(macAddress)
        self.osVersion = osVersion
        self.lastConnectedAt = lastConnectedAt
    }

    var displaySubtitle: String {
        if !modelName.isEmpty {
            return "\(modelName) • \(ipAddress)"
        }
        return ipAddress
    }

    var hasValidMAC: Bool {
        guard let mac = macAddress else { return false }
        return Self.parseMACBytes(mac) != nil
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
