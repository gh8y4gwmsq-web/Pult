import SwiftUI

struct InstalledTVApp: Identifiable, Hashable, Sendable {
    let id: String
    let appId: String
    let name: String
    let appType: Int
    let isRunning: Bool

    var launchType: TizenApp.LaunchType {
        appType == 4 ? .native : .deepLink
    }

    init(appId: String, name: String, appType: Int = 2, isRunning: Bool = false) {
        self.id = appId
        self.appId = appId
        self.name = name
        self.appType = appType
        self.isRunning = isRunning
    }
}

struct TizenApp: Identifiable, Hashable, Sendable {
    enum LaunchType: String, Sendable {
        case deepLink = "DEEP_LINK"
        case native = "NATIVE_LAUNCH"
    }

    let id: String
    let appId: String
    let fallbackAppIds: [String]
    let matchKeywords: [String]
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
            fallbackAppIds: ["9Ur5IzDKqV.TizenYouTube"],
            matchKeywords: ["youtube"],
            name: "YouTube",
            shortMark: "YT",
            systemImage: "play.rectangle.fill",
            launchType: .deepLink,
            accentHex: 0xFF3B30
        ),
        TizenApp(
            id: "netflix",
            appId: "3201907018807",
            fallbackAppIds: ["11101200001"],
            matchKeywords: ["netflix"],
            name: "Netflix",
            shortMark: "N",
            systemImage: "film.fill",
            launchType: .deepLink,
            accentHex: 0xE50914
        ),
        TizenApp(
            id: "prime",
            appId: "3201910019365",
            fallbackAppIds: ["3201512006785"],
            matchKeywords: ["prime video", "amazon prime", "prime"],
            name: "Prime Video",
            shortMark: "PV",
            systemImage: "sparkles.tv.fill",
            launchType: .deepLink,
            accentHex: 0x00A8E1
        ),
        TizenApp(
            id: "spotify",
            appId: "3201606009684",
            fallbackAppIds: ["3201606009684"],
            matchKeywords: ["spotify"],
            name: "Spotify",
            shortMark: "SP",
            systemImage: "waveform",
            launchType: .deepLink,
            accentHex: 0x1ED760
        ),
        TizenApp(
            id: "browser",
            appId: "org.tizen.browser",
            fallbackAppIds: ["3201907018784", "3201710015016", "com.samsung.tv.browser"],
            matchKeywords: ["internet", "browser", "браузер", "web"],
            name: "Browser",
            shortMark: "WEB",
            systemImage: "globe",
            launchType: .native,
            accentHex: 0x5EA8FF
        )
    ]
}
