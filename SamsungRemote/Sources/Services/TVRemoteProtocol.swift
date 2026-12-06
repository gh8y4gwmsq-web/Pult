import Foundation
import Network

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

/// Swift 6 Sendable wrapper around URLSessionWebSocketTask using completion-handler bridges
/// so non-Sendable URLSessionWebSocketTask instances never cross actor boundaries in async calls.
final class SendableWebSocketConnection: @unchecked Sendable {
    private let session: URLSession
    private let task: URLSessionWebSocketTask

    init(url: URL, delegate: LocalTVTLSSessionDelegate?, timeoutIntervalForRequest: TimeInterval = 300) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeoutIntervalForRequest
        config.timeoutIntervalForResource = 0
        config.waitsForConnectivity = false

        let createdSession = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        let createdTask = createdSession.webSocketTask(with: url)
        createdTask.maximumMessageSize = 4_194_304
        self.session = createdSession
        self.task = createdTask
    }

    func resume() {
        task.resume()
    }

    func sendText(_ text: String) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            task.send(.string(text)) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    func receiveData() async throws -> Data {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            task.receive { result in
                switch result {
                case .success(let message):
                    switch message {
                    case .string(let text):
                        continuation.resume(returning: Data(text.utf8))
                    case .data(let data):
                        continuation.resume(returning: data)
                    @unknown default:
                        continuation.resume(returning: Data())
                    }
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func sendPing() async -> Bool {
        await withCheckedContinuation { continuation in
            task.sendPing { error in
                continuation.resume(returning: error == nil)
            }
        }
    }

    func close() {
        task.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
    }
}

/// Swift 6 Sendable wrapper around NWPathMonitor.
final class WiFiPathObserver: @unchecked Sendable {
    private let monitor: NWPathMonitor
    private let queue: DispatchQueue

    init(label: String, onUpdate: @escaping @Sendable (Bool) -> Void) {
        let queue = DispatchQueue(label: label, qos: .utility)
        let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
        monitor.pathUpdateHandler = { path in
            onUpdate(path.status == .satisfied)
        }
        self.monitor = monitor
        self.queue = queue
        monitor.start(queue: queue)
    }

    func stop() {
        monitor.cancel()
    }
}
