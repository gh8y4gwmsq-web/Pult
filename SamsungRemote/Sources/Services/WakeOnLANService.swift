import Darwin
import Foundation

enum WakeOnLANError: LocalizedError, Sendable {
    case missingOrInvalidMAC
    case socketFailed(Int32)
    case sendFailed

    var errorDescription: String? {
        switch self {
        case .missingOrInvalidMAC:
            return "MAC-адрес телевизора не сохранён. Обновите данные ТВ, когда он включён, или введите MAC вручную."
        case .socketFailed(let code):
            return "Не удалось создать UDP-сокет для Wake-on-LAN (код \(code))."
        case .sendFailed:
            return "Не удалось отправить Magic Packet. Проверьте разрешение «Локальная сеть» в настройках iPhone."
        }
    }
}

enum WakeOnLANService {
    /// Sends a standard 102-byte UDP Wake-on-LAN Magic Packet (6x 0xFF + 16x MAC) on port 9
    /// to both the TV's /24 subnet broadcast address and global broadcast 255.255.255.255.
    static func wake(macAddress: String?, tvIPAddress: String?) async throws {
        guard let macAddress, let macBytes = TVDevice.parseMACBytes(macAddress) else {
            throw WakeOnLANError.missingOrInvalidMAC
        }

        var packet = [UInt8]()
        packet.reserveCapacity(102)
        packet.append(contentsOf: repeatElement(UInt8(0xFF), count: 6))
        for _ in 0..<16 {
            packet.append(contentsOf: macBytes)
        }

        var targets = ["255.255.255.255"]
        if let subnetBroadcast = deriveSubnetBroadcast(from: tvIPAddress),
           !targets.contains(subnetBroadcast) {
            targets.insert(subnetBroadcast, at: 0)
        }

        let magicPacket = packet
        let broadcastTargets = targets

        try await Task.detached(priority: .userInitiated) {
            let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard fd >= 0 else {
                throw WakeOnLANError.socketFailed(errno)
            }
            defer { Darwin.close(fd) }

            var broadcastFlag: Int32 = 1
            _ = Darwin.setsockopt(
                fd,
                SOL_SOCKET,
                SO_BROADCAST,
                &broadcastFlag,
                socklen_t(MemoryLayout<Int32>.size)
            )

            var sentAny = false

            // Send 3 short bursts to improve reliability over Wi-Fi standby (WoWLAN).
            for burst in 0..<3 {
                for target in broadcastTargets {
                    var addr = sockaddr_in()
                    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                    addr.sin_family = sa_family_t(AF_INET)
                    addr.sin_port = UInt16(9).bigEndian
                    guard Darwin.inet_pton(AF_INET, target, &addr.sin_addr) == 1 else { continue }

                    let result = magicPacket.withUnsafeBytes { rawBuf -> Int in
                        guard let base = rawBuf.baseAddress else { return -1 }
                        return withUnsafePointer(to: &addr) { ptr in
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

                    if result == magicPacket.count {
                        sentAny = true
                    }
                }

                if burst < 2 {
                    usleep(120_000)
                }
            }

            if !sentAny {
                throw WakeOnLANError.sendFailed
            }
        }.value
    }

    private static func deriveSubnetBroadcast(from ip: String?) -> String? {
        guard let ip, TVDevice.isValidIPv4(ip) else { return nil }
        let parts = ip.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ".")
        guard parts.count == 4 else { return nil }
        return "\(parts[0]).\(parts[1]).\(parts[2]).255"
    }
}
