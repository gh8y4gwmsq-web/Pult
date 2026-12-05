import Foundation

enum RemoteKey: String, Sendable {
    // Power & system
    case power = "KEY_POWER"
    case home = "KEY_HOME"
    case back = "KEY_RETURN"
    case exit = "KEY_EXIT"
    case source = "KEY_SOURCE"
    case menu = "KEY_MENU"
    case info = "KEY_INFO"
    case guide = "KEY_GUIDE"

    // Navigation
    case up = "KEY_UP"
    case down = "KEY_DOWN"
    case left = "KEY_LEFT"
    case right = "KEY_RIGHT"
    case enter = "KEY_ENTER"

    // Volume & channels
    case volumeUp = "KEY_VOLUP"
    case volumeDown = "KEY_VOLDOWN"
    case mute = "KEY_MUTE"
    case channelUp = "KEY_CHUP"
    case channelDown = "KEY_CHDOWN"
    case channelList = "KEY_CH_LIST"

    // Media transport
    case play = "KEY_PLAY"
    case pause = "KEY_PAUSE"
    case playBack = "KEY_PLAY_BACK"
    case stop = "KEY_STOP"
    case rewind = "KEY_REWIND"
    case fastForward = "KEY_FF"
}

enum RemoteKeyCommand: String, Sendable {
    case click = "Click"
    case press = "Press"
    case release = "Release"
}
