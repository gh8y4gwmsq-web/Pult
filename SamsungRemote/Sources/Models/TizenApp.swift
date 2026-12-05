import SwiftUI

struct TizenApp: Identifiable, Hashable, Sendable {
    enum LaunchType: String, Sendable {
        case deepLink = "DEEP_LINK"
        case native = "NATIVE_LAUNCH"
    }

    let id: String
    let appId: String
    let fallbackAppId: String?
    let name: String
    let shortMark: String
    let systemImage: String
    let launchType: LaunchType
    let accentHex: UInt32

    var accentColor: Color {
        let r = Double((accentHex >> 16) & 0xFF) / 255.0
        let g = Double((accentHex >> 8) & 0xFF) / 255.0
        let b = Double(accentHex & 0xFF) / 255.0
        return Color(red: r, green: g, blue: b)
    }

    static let defaults: [TizenApp] = [
        TizenApp(
            id: "youtube",
            appId: "111299001912",
            fallbackAppId: nil,
            name: "YouTube",
            shortMark: "YT",
            systemImage: "play.rectangle.fill",
            launchType: .deepLink,
            accentHex: 0xFF2D2D
        ),
        TizenApp(
            id: "netflix",
            appId: "3201907018807",
            fallbackAppId: "11101200001",
            name: "Netflix",
            shortMark: "N",
            systemImage: "film.fill",
            launchType: .deepLink,
            accentHex: 0xE50914
        ),
        TizenApp(
            id: "prime",
            appId: "3201910019365",
            fallbackAppId: nil,
            name: "Prime Video",
            shortMark: "PV",
            systemImage: "sparkles.tv.fill",
            launchType: .deepLink,
            accentHex: 0x00A8E1
        ),
        TizenApp(
            id: "spotify",
            appId: "3201606009684",
            fallbackAppId: nil,
            name: "Spotify",
            shortMark: "SP",
            systemImage: "waveform",
            launchType: .deepLink,
            accentHex: 0x1DB954
        ),
        TizenApp(
            id: "browser",
            appId: "org.tizen.browser",
            fallbackAppId: nil,
            name: "Browser",
            shortMark: "WEB",
            systemImage: "globe",
            launchType: .native,
            accentHex: 0x5EA8FF
        )
    ]
}
