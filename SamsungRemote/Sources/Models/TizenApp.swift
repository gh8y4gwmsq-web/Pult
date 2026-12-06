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
    let androidPackageIds: [String]
    let androidDeepLinks: [String]
    let castAppId: String?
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

    var preferredAndroidAppLinks: [String] {
        var links = androidDeepLinks
        for pkg in androidPackageIds {
            links.append("market://launch?id=\(pkg)")
        }
        return links
    }

    func candidateAppIDs(for brand: TVBrand) -> [String] {
        switch brand {
        case .samsung:
            return [appId] + fallbackAppIds
        case .lg:
            return lgAppIds
        case .yasin:
            return androidPackageIds + dialAppNames + lgAppIds
        case .roku:
            return rokuAppIds
        case .sony, .philips, .dial:
            return androidPackageIds + dialAppNames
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
            androidPackageIds: ["com.google.android.youtube.tv"],
            androidDeepLinks: ["https://www.youtube.com"],
            castAppId: "233637DE",
            matchKeywords: ["youtube"],
            name: "YouTube",
            shortMark: "YT",
            systemImage: "play.rectangle.fill",
            launchType: .deepLink,
            accentHex: 0xFF3B30
        ),
        TizenApp(
            id: "msx",
            appId: "3201809016967",
            fallbackAppIds: ["vV6pP5lK9k.MediaStationX", "MediaStationX"],
            lgAppIds: ["msx", "mediastationx", "com.msx.tv"],
            rokuAppIds: ["559862"],
            dialAppNames: ["MediaStationX", "Media Station X", "de.benzac.msx"],
            androidPackageIds: ["de.benzac.msx"],
            androidDeepLinks: ["msx://", "http://msx.benzac.de"],
            castAppId: nil,
            matchKeywords: ["media station x", "mediastation x", "mediastationx", "msx"],
            name: "MediaStation X",
            shortMark: "MSX",
            systemImage: "play.square.stack.fill",
            launchType: .deepLink,
            accentHex: 0x38B6FF
        ),
        TizenApp(
            id: "iptvportal",
            appId: "3201610010815",
            fallbackAppIds: ["3201805016278", "111477001081", "iptvportal"],
            lgAppIds: ["iptvportal", "ru.iptvportal.tv", "com.iptvportal.app"],
            rokuAppIds: [],
            dialAppNames: ["IPTVPortal", "IPTV Portal", "ru.iptvportal.stb"],
            androidPackageIds: ["ru.iptvportal.stb", "ru.iptvportal.android", "com.iptvportal.app"],
            androidDeepLinks: [],
            castAppId: nil,
            matchKeywords: ["iptv portal", "iptvportal", "iptv-portal", "иптв портал"],
            name: "IPTV Portal",
            shortMark: "IPTV",
            systemImage: "tv.and.mediabox",
            launchType: .deepLink,
            accentHex: 0x26D07C
        ),
        TizenApp(
            id: "lampa",
            appId: "lampa",
            fallbackAppIds: ["com.lampa.tv", "Lampa"],
            lgAppIds: ["lampa", "lampa.app", "com.lampa.tv"],
            rokuAppIds: [],
            dialAppNames: ["Lampa", "top.rootu.lampa", "top.lampa.app"],
            androidPackageIds: ["top.rootu.lampa", "top.lampa.app"],
            androidDeepLinks: [],
            castAppId: nil,
            matchKeywords: ["lampa", "лампа"],
            name: "Lampa",
            shortMark: "LMP",
            systemImage: "lamp.desk.fill",
            launchType: .deepLink,
            accentHex: 0xFFB830
        ),
        TizenApp(
            id: "kinopoisk",
            appId: "3202104023251",
            fallbackAppIds: ["3201811017309", "3201908018993"],
            lgAppIds: ["kinopoisk", "ru.kinopoisk.tv"],
            rokuAppIds: [],
            dialAppNames: ["Kinopoisk", "ru.kinopoisk"],
            androidPackageIds: ["ru.kinopoisk", "ru.kinopoisk.tv"],
            androidDeepLinks: ["https://hd.kinopoisk.ru"],
            castAppId: nil,
            matchKeywords: ["кинопоиск", "kinopoisk"],
            name: "Кинопоиск",
            shortMark: "КП",
            systemImage: "play.tv.fill",
            launchType: .deepLink,
            accentHex: 0xFF6B00
        ),
        TizenApp(
            id: "ssiptv",
            appId: "3201511006428",
            fallbackAppIds: ["111399000720", "ssiptv"],
            lgAppIds: ["ssiptv", "com.ssiptv.app"],
            rokuAppIds: [],
            dialAppNames: ["SSIPTV", "SS IPTV", "com.ssiptv.app"],
            androidPackageIds: ["com.ssiptv.app", "com.ssiptv.android"],
            androidDeepLinks: [],
            castAppId: nil,
            matchKeywords: ["ss iptv", "ssiptv", "ss-iptv"],
            name: "SS IPTV",
            shortMark: "SS",
            systemImage: "antenna.radiowaves.left.and.right",
            launchType: .deepLink,
            accentHex: 0x4E8BFF
        ),
        TizenApp(
            id: "ottplayer",
            appId: "3201504002320",
            fallbackAppIds: ["ottplayer", "111399001380"],
            lgAppIds: ["ottplayer", "tv.ottplayer.app", "ott-play"],
            rokuAppIds: [],
            dialAppNames: ["OTTPlayer", "OTT Player", "tv.ottplayer.app"],
            androidPackageIds: ["tv.ottplayer.app", "com.ottplayer"],
            androidDeepLinks: [],
            castAppId: nil,
            matchKeywords: ["ottplayer", "ott player", "ott-play", "ott play"],
            name: "OTT Player",
            shortMark: "OTT",
            systemImage: "dot.radiowaves.up.forward",
            launchType: .deepLink,
            accentHex: 0x7A6CFF
        ),
        TizenApp(
            id: "ivi",
            appId: "111299000909",
            fallbackAppIds: ["3201504002221", "3201908018950"],
            lgAppIds: ["ivi.client", "tv.ivi", "ru.ivi.client"],
            rokuAppIds: [],
            dialAppNames: ["Ivi", "ru.ivi.client", "ru.digitalaccess.ivi"],
            androidPackageIds: ["ru.ivi.client", "ru.digitalaccess.ivi"],
            androidDeepLinks: ["https://www.ivi.ru"],
            castAppId: nil,
            matchKeywords: ["иви", "ivi"],
            name: "Иви",
            shortMark: "IVI",
            systemImage: "film.stack.fill",
            launchType: .deepLink,
            accentHex: 0xEA2A52
        ),
        TizenApp(
            id: "okko",
            appId: "3201606009567",
            fallbackAppIds: ["111477000604", "okko"],
            lgAppIds: ["okko", "tv.okko", "ru.more.play"],
            rokuAppIds: [],
            dialAppNames: ["Okko", "tv.okko.androidtv"],
            androidPackageIds: ["tv.okko.androidtv"],
            androidDeepLinks: ["https://okko.tv"],
            castAppId: nil,
            matchKeywords: ["okko", "окко"],
            name: "Okko",
            shortMark: "OK",
            systemImage: "circle.hexagonpath.fill",
            launchType: .deepLink,
            accentHex: 0x8F4DFF
        ),
        TizenApp(
            id: "vkvideo",
            appId: "3202203026841",
            fallbackAppIds: ["com.vk.vkvideo.tv", "vkvideo"],
            lgAppIds: ["vkvideo", "com.vk.vkvideo.tv"],
            rokuAppIds: [],
            dialAppNames: ["VKVideo", "VK Video", "com.vk.tv"],
            androidPackageIds: ["com.vk.tv", "com.vk.vkvideo"],
            androidDeepLinks: ["https://vkvideo.ru"],
            castAppId: nil,
            matchKeywords: ["vk видео", "vk video", "вк видео", "vkvideo"],
            name: "VK Видео",
            shortMark: "VK",
            systemImage: "play.circle.fill",
            launchType: .deepLink,
            accentHex: 0x0077FF
        ),
        TizenApp(
            id: "netflix",
            appId: "3201907018807",
            fallbackAppIds: ["11101200001", "3201907018807"],
            lgAppIds: ["netflix"],
            rokuAppIds: ["12"],
            dialAppNames: ["Netflix"],
            androidPackageIds: ["com.netflix.ninja"],
            androidDeepLinks: ["https://www.netflix.com"],
            castAppId: "CA5E8412",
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
            androidPackageIds: ["com.amazon.amazonvideo.livingroom"],
            androidDeepLinks: ["https://www.primevideo.com"],
            castAppId: nil,
            matchKeywords: ["prime video", "amazon prime", "prime"],
            name: "Prime Video",
            shortMark: "PV",
            systemImage: "sparkles.tv.fill",
            launchType: .deepLink,
            accentHex: 0x00A8E1
        ),
        TizenApp(
            id: "twitch",
            appId: "3202203026853",
            fallbackAppIds: ["111477001616", "twitch"],
            lgAppIds: ["tv.twitch.tv.starscream", "twitch"],
            rokuAppIds: ["50539"],
            dialAppNames: ["Twitch", "tv.twitch.android.app"],
            androidPackageIds: ["tv.twitch.android.app"],
            androidDeepLinks: ["https://www.twitch.tv"],
            castAppId: "D87158E6",
            matchKeywords: ["twitch"],
            name: "Twitch",
            shortMark: "TW",
            systemImage: "gamecontroller.fill",
            launchType: .deepLink,
            accentHex: 0x9146FF
        ),
        TizenApp(
            id: "plex",
            appId: "3201512006963",
            fallbackAppIds: ["3201512006963", "plex"],
            lgAppIds: ["cdp-30", "plex"],
            rokuAppIds: ["13535"],
            dialAppNames: ["Plex", "com.plexapp.android"],
            androidPackageIds: ["com.plexapp.android"],
            androidDeepLinks: [],
            castAppId: "9AC194DC",
            matchKeywords: ["plex"],
            name: "Plex",
            shortMark: "PX",
            systemImage: "chevron.right.square.fill",
            launchType: .deepLink,
            accentHex: 0xE5A00D
        ),
        TizenApp(
            id: "spotify",
            appId: "3201606009684",
            fallbackAppIds: ["3201606009684"],
            lgAppIds: ["spotify-beehive", "spotify"],
            rokuAppIds: ["22297"],
            dialAppNames: ["Spotify"],
            androidPackageIds: ["com.spotify.tv.android"],
            androidDeepLinks: ["https://open.spotify.com"],
            castAppId: "CC32E753",
            matchKeywords: ["spotify"],
            name: "Spotify",
            shortMark: "SP",
            systemImage: "waveform",
            launchType: .deepLink,
            accentHex: 0x1ED760
        ),
        TizenApp(
            id: "appletv",
            appId: "3201807016597",
            fallbackAppIds: ["3202004020674"],
            lgAppIds: ["com.apple.appletv"],
            rokuAppIds: ["551012"],
            dialAppNames: ["AppleTV"],
            androidPackageIds: ["com.apple.atve.androidtv.appletv"],
            androidDeepLinks: [],
            castAppId: nil,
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
            androidPackageIds: ["com.tcl.browser", "com.google.android.tv.browser", "com.android.tv.browser"],
            androidDeepLinks: ["https://www.google.com"],
            castAppId: nil,
            matchKeywords: ["internet", "browser", "браузер", "web", "веб"],
            name: "Browser",
            shortMark: "WEB",
            systemImage: "globe",
            launchType: .native,
            accentHex: 0x5EA8FF
        )
    ]
}
