import SwiftUI

struct InstalledTVApp: Identifiable, Hashable, Sendable {
    let id: String
    let appId: String
    let name: String
    let appType: Int
    let isRunning: Bool
    let extraPayload: String?

    var launchType: TizenApp.LaunchType {
        appType == 4 ? .native : .deepLink
    }

    init(
        appId: String,
        name: String,
        appType: Int = 2,
        isRunning: Bool = false,
        extraPayload: String? = nil
    ) {
        self.id = appId
        self.appId = appId
        self.name = name
        self.appType = appType
        self.isRunning = isRunning
        self.extraPayload = extraPayload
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
    let lgAppIds: [String]
    let rokuAppIds: [String]
    let dialAppNames: [String]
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

    func candidateAppIDs(for brand: TVBrand) -> [String] {
        switch brand {
        case .samsung:
            return [appId] + fallbackAppIds
        case .lg:
            return lgAppIds
        case .roku:
            return rokuAppIds
        case .sony, .philips, .dial:
            return dialAppNames
        }
    }

    static let defaults: [TizenApp] = [
        TizenApp(
            id: "youtube",
            appId: "111299001912",
            fallbackAppIds: ["9Ur5IzDKqV.TizenYouTube", "111299000769"],
            lgAppIds: ["youtube.leanback.v4", "youtube.leanback.v4.dev"],
            rokuAppIds: ["837"],
            dialAppNames: ["YouTube", "YouTubeTV"],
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
            fallbackAppIds: ["11101200001", "3201907018807"],
            lgAppIds: ["netflix"],
            rokuAppIds: ["12"],
            dialAppNames: ["Netflix"],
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
            lgAppIds: ["amazon", "amazon.alexa.view"],
            rokuAppIds: ["13"],
            dialAppNames: ["AmazonInstantVideo", "PrimeVideo"],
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
            lgAppIds: ["spotify-beehive", "spotify"],
            rokuAppIds: ["22297"],
            dialAppNames: ["Spotify"],
            matchKeywords: ["spotify"],
            name: "Spotify",
            shortMark: "SP",
            systemImage: "waveform",
            launchType: .deepLink,
            accentHex: 0x1ED760
        ),
        TizenApp(
            id: "kinopoisk",
            appId: "3202104023251",
            fallbackAppIds: ["3201811017309", "3201908018993"],
            lgAppIds: ["kinopoisk", "ru.kinopoisk.tv"],
            rokuAppIds: [],
            dialAppNames: ["Kinopoisk"],
            matchKeywords: ["кинопоиск", "kinopoisk"],
            name: "Кинопоиск",
            shortMark: "КП",
            systemImage: "play.tv.fill",
            launchType: .deepLink,
            accentHex: 0xFF6B00
        ),
        TizenApp(
            id: "appletv",
            appId: "3201807016597",
            fallbackAppIds: ["3202004020674"],
            lgAppIds: ["com.apple.appletv"],
            rokuAppIds: ["551012"],
            dialAppNames: ["AppleTV"],
            matchKeywords: ["apple tv"],
            name: "Apple TV",
            shortMark: "TV+",
            systemImage: "tv.fill",
            launchType: .deepLink,
            accentHex: 0xA8B5C8
        ),
        TizenApp(
            id: "browser",
            appId: "org.tizen.browser",
            fallbackAppIds: ["3201907018784", "3201710015016", "com.samsung.tv.browser"],
            lgAppIds: ["com.webos.app.browser"],
            rokuAppIds: [],
            dialAppNames: ["Browser"],
            matchKeywords: ["internet", "browser", "браузер", "web", "веб"],
            name: "Browser",
            shortMark: "WEB",
            systemImage: "globe",
            launchType: .native,
            accentHex: 0x5EA8FF
        )
    ]
}
