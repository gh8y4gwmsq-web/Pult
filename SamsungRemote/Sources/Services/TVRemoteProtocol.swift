import Foundation

enum WebSocketClientEvent: Sendable {
    case statusChanged(ConnectionStatus)
    case tokenReceived(deviceID: UUID, token: String)
    case installedAppsLoaded([InstalledTVApp])
    case pinPairingRequired(deviceID: UUID)
    case messageError(String)
}

enum AppLaunchResult: Sendable {
    case confirmed
    case sentNoAck
    case failed(String?)
}

/// Shared self-signed TLS trust delegate for local LAN Smart TVs (Samsung 8002, LG 3001, Philips 1926).
final class LocalTVTLSSessionDelegate: NSObject, URLSessionDelegate, URLSessionWebSocketDelegate, Sendable {
    private let allowedHost: String
    private let allowedPorts: Set<Int>
    private let onOpen: (@Sendable () -> Void)?
    private let onClose: (@Sendable (URLSessionWebSocketTask.CloseCode, String?) -> Void)?

    init(
        allowedHost: String,
        allowedPorts: Set<Int> = [8002, 3001, 1926],
        onOpen: (@Sendable () -> Void)? = nil,
        onClose: (@Sendable (URLSessionWebSocketTask.CloseCode, String?) -> Void)? = nil
    ) {
        self.allowedHost = allowedHost
        self.allowedPorts = allowedPorts
        self.onOpen = onOpen
        self.onClose = onClose
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let space = challenge.protectionSpace
        if space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           space.host == allowedHost,
           allowedPorts.contains(space.port),
           let serverTrust = space.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: serverTrust))
            return
        }
        completionHandler(.performDefaultHandling, nil)
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol protocol: String?
    ) {
        onOpen?()
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        let text = reason.flatMap { String(data: $0, encoding: .utf8) }
        onClose?(closeCode, text)
    }
}
