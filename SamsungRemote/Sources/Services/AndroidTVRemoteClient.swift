import CryptoKit
import Foundation
import Network
import Security
import UIKit

enum AndroidTVPairingSubmitResult: Sendable {
    case success
    case invalidCode(String)
    case failed(String)
}

/// Full native Swift 6 client for **Android TV Remote Protocol v2**:
/// - Mutual-TLS Pairing on TCP port `6467` (triggers the 6-character code prompt on TV screen)
/// - Mutual-TLS Remote Control on TCP port `6466` (keepalive pings, D-pad/OK/Vol/Media keys, IME keyboard, app deep links)
actor AndroidTVRemoteClient {
    private let onEvent: @Sendable (WebSocketClientEvent) -> Void

    private var activeDevice: TVDevice?
    private var transport: AndroidTVTransport?
    private var reconnectTask: Task<Void, Never>?
    private var monitorTask: Task<Void, Never>?

    private var generation: UInt64 = 0
    private var reconnectAttempt: Int = 0
    private var shouldAutoReconnect: Bool = false

    private var isPairingMode: Bool = false
    private var isRemoteReady: Bool = false
    private var didReceiveRemoteConfigure: Bool = false

    private var imeCounter: Int32 = 1
    private var fieldCounter: Int32 = 1
    private var currentFieldText: String = ""

    private var clientModulus: Data?
    private var clientExponent: Data?
    private var serverModulus: Data?
    private var serverExponent: Data?

    private var pendingPairingAckContinuation: CheckedContinuation<AndroidTVPairingSubmitResult, Never>?

    init(onEvent: @escaping @Sendable (WebSocketClientEvent) -> Void) {
        self.onEvent = onEvent
    }

    func connect(to device: TVDevice, forcePairing: Bool = false) {
        tearDown(resetReconnect: true)
        activeDevice = device
        shouldAutoReconnect = true
        reconnectAttempt = 0
        imeCounter = 1
        fieldCounter = 1
        currentFieldText = ""

        if forcePairing {
            KeychainStore.deleteToken(for: Self.pairedMarkerKey(for: device))
        }

        let hasPairedMarker = KeychainStore.loadToken(for: Self.pairedMarkerKey(for: device)) != nil
        if forcePairing || !hasPairedMarker {
            startPairingSession(device: device)
        } else {
            startRemoteSession(device: device, isReconnect: false)
        }
    }

    func disconnect(userInitiated: Bool = true) {
        if userInitiated {
            shouldAutoReconnect = false
            activeDevice = nil
            reconnectAttempt = 0
        }
        tearDown(resetReconnect: true)
        emit(.statusChanged(.disconnected))
    }

    func ensureConnected() async {
        guard let device = activeDevice, shouldAutoReconnect else { return }
        if isRemoteReady, transport != nil {
            emit(.statusChanged(.connected))
            return
        }
        if isPairingMode, transport != nil {
            return
        }
        let hasPairedMarker = KeychainStore.loadToken(for: Self.pairedMarkerKey(for: device)) != nil
        if hasPairedMarker {
            startRemoteSession(device: device, isReconnect: false)
        } else {
            startPairingSession(device: device)
        }
    }

    func submitPairingCode(_ rawCode: String) async -> AndroidTVPairingSubmitResult {
        let normalized = rawCode
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()

        guard normalized.count == 6,
              let codeBytes = Data(androidTVHexString: normalized),
              codeBytes.count == 3 else {
            return .invalidCode("Введите ровно 6 символов (цифры 0-9 и буквы A-F) с экрана ТВ.")
        }

        guard isPairingMode, let transport else {
            return .failed("Соединение для сопряжения закрыто. Попробуйте переподключиться.")
        }

        guard let cMod = clientModulus,
              let cExp = clientExponent,
              let sMod = serverModulus,
              let sExp = serverExponent else {
            return .failed("Не получены параметры сертификата ТВ. Повторите сопряжение.")
        }

        var hasher = SHA256()
        hasher.update(data: cMod)
        hasher.update(data: cExp)
        hasher.update(data: sMod)
        hasher.update(data: sExp)
        hasher.update(data: codeBytes.dropFirst(1))
        let digest = Data(hasher.finalize())

        guard let firstDigestByte = digest.first, firstDigestByte == codeBytes[codeBytes.startIndex] else {
            return .invalidCode("Неверный код — проверьте символы на экране телевизора.")
        }

        let secretMsg = AndroidTVProtobuf.pairingSecretMessage(secret: digest)
        transport.sendFrame(secretMsg)

        let outcome = await withCheckedContinuation { (continuation: CheckedContinuation<AndroidTVPairingSubmitResult, Never>) in
            self.pendingPairingAckContinuation = continuation
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(6))
                await self?.timeoutPendingPairingAck()
            }
        }

        if case .success = outcome, let device = activeDevice {
            KeychainStore.saveToken("paired_v2", for: Self.pairedMarkerKey(for: device))
            emit(.tokenReceived(deviceID: device.id, token: "androidtv_v2_paired"))
            startRemoteSession(device: device, isReconnect: false)
        }

        return outcome
    }

    func cancelPairing() {
        if let cont = pendingPairingAckContinuation {
            pendingPairingAckContinuation = nil
            cont.resume(returning: .failed("Сопряжение отменено"))
        }
        isPairingMode = false
        transport?.stop()
        transport = nil
        emit(.statusChanged(.disconnected))
    }

    func sendKey(_ key: RemoteKey) async -> Bool {
        guard isRemoteReady, let transport else { return false }
        guard let code = AndroidTVKeyCode.keyCode(for: key) else { return false }
        let msg = AndroidTVProtobuf.remoteKeyInject(keyCode: code, direction: 3)
        transport.sendFrame(msg)
        return true
    }

    func sendInputString(_ text: String, finishInput: Bool = false) async -> Bool {
        guard isRemoteReady, let transport else { return false }
        let msg = AndroidTVProtobuf.remoteImeBatchEdit(
            imeCounter: imeCounter,
            fieldCounter: fieldCounter,
            replaceStart: 0,
            replaceEnd: Int32(currentFieldText.count),
            newValue: text
        )
        currentFieldText = text
        imeCounter &+= 1
        transport.sendFrame(msg)

        if finishInput {
            try? await Task.sleep(for: .milliseconds(70))
            _ = await sendInputEnd()
        }
        return true
    }

    func sendInputEnd() async -> Bool {
        guard isRemoteReady, let transport else { return false }
        let msg = AndroidTVProtobuf.remoteKeyInject(keyCode: 66 /* KEYCODE_ENTER */, direction: 3)
        transport.sendFrame(msg)
        return true
    }

    func launchAppLink(_ appLink: String) async -> Bool {
        guard isRemoteReady, let transport, !appLink.isEmpty else { return false }
        let msg = AndroidTVProtobuf.remoteAppLinkLaunchRequest(appLink: appLink)
        transport.sendFrame(msg)
        return true
    }

    // MARK: - Pairing (:6467) & Remote (:6466) Session Lifecycle

    private func startPairingSession(device: TVDevice) {
        tearDown(resetReconnect: true)
        guard let pubBundle = AndroidTVIdentityStore.loadOrCreatePublicComponents() else {
            emit(.messageError("Не удалось создать TLS-сертификат для Android TV"))
            emit(.statusChanged(.disconnected))
            return
        }

        generation &+= 1
        let gen = generation
        isPairingMode = true
        isRemoteReady = false
        didReceiveRemoteConfigure = false
        clientModulus = pubBundle.modulus
        clientExponent = pubBundle.exponent
        serverModulus = nil
        serverExponent = nil

        emit(.statusChanged(.connecting))

        let conn = AndroidTVTransport(
            ip: device.ipAddress,
            port: 6467,
            onReady: { [weak self] sMod, sExp in
                Task { [weak self] in
                    await self?.handlePairingSocketReady(generation: gen, serverModulus: sMod, serverExponent: sExp)
                }
            },
            onPacket: { [weak self] payload in
                Task { [weak self] in
                    await self?.handlePairingPacket(generation: gen, data: payload)
                }
            },
            onDisconnect: { [weak self] reason in
                Task { [weak self] in
                    await self?.handleSocketClosed(generation: gen, wasPairing: true, errorDescription: reason)
                }
            }
        )
        self.transport = conn
        conn.start()
    }

    private func startRemoteSession(device: TVDevice, isReconnect: Bool) {
        tearDown(resetReconnect: !isReconnect)
        guard let pubBundle = AndroidTVIdentityStore.loadOrCreatePublicComponents() else {
            emit(.statusChanged(.disconnected))
            return
        }

        generation &+= 1
        let gen = generation
        isPairingMode = false
        isRemoteReady = false
        didReceiveRemoteConfigure = false
        clientModulus = pubBundle.modulus
        clientExponent = pubBundle.exponent

        if isReconnect {
            emit(.statusChanged(.reconnecting(attempt: reconnectAttempt)))
        } else {
            emit(.statusChanged(.connecting))
        }

        let conn = AndroidTVTransport(
            ip: device.ipAddress,
            port: 6466,
            onReady: { [weak self] _, _ in
                Task { [weak self] in
                    await self?.handleRemoteSocketReady(generation: gen)
                }
            },
            onPacket: { [weak self] payload in
                Task { [weak self] in
                    await self?.handleRemotePacket(generation: gen, data: payload)
                }
            },
            onDisconnect: { [weak self] reason in
                Task { [weak self] in
                    await self?.handleSocketClosed(generation: gen, wasPairing: false, errorDescription: reason)
                }
            }
        )
        self.transport = conn
        conn.start()

        // If TV does not send remote_configure promptly after TLS connects (untrusted cert), initiate pairing (:6467).
        monitorTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4.0))
            guard !Task.isCancelled else { return }
            await self?.checkHandshakeTimeout(generation: gen)
        }
    }

    private func handlePairingSocketReady(generation gen: UInt64, serverModulus: Data?, serverExponent: Data?) async {
        guard gen == self.generation, isPairingMode else { return }
        self.serverModulus = serverModulus
        self.serverExponent = serverExponent

        let deviceName = await MainActor.run { UIDevice.current.name }
        guard gen == self.generation, isPairingMode, let transport = self.transport else { return }

        let clientName = deviceName.isEmpty ? "iPhone TV Remote" : deviceName
        let req = AndroidTVProtobuf.pairingRequestMessage(
            serviceName: "androidtvremote2",
            clientName: clientName
        )
        transport.sendFrame(req)
    }

    private func handlePairingPacket(generation gen: UInt64, data: Data) {
        guard gen == self.generation, isPairingMode, let transport else { return }
        let fields = AndroidTVProtobuf.decodeTopLevelFields(data)

        let status = fields[2]?.firstVarint ?? 200
        if status != 200 {
            if let cont = pendingPairingAckContinuation {
                pendingPairingAckContinuation = nil
                cont.resume(returning: .invalidCode("ТВ отклонил код (ошибка \(status)). Проверьте символы."))
                return
            }
            emit(.messageError("Ошибка сопряжения Android TV (код \(status))"))
            return
        }

        // Field 11: pairing_request_ack -> send pairing_option
        if fields[11] != nil {
            let optionMsg = AndroidTVProtobuf.pairingOptionMessage()
            transport.sendFrame(optionMsg)
            return
        }

        // Field 20: pairing_option -> send pairing_configuration
        if fields[20] != nil {
            let configMsg = AndroidTVProtobuf.pairingConfigurationMessage()
            transport.sendFrame(configMsg)
            return
        }

        // Field 31: pairing_configuration_ack -> TV is now displaying the 6-char hex code!
        if fields[31] != nil {
            emit(.statusChanged(.awaitingApproval))
            if let device = activeDevice {
                emit(.pinPairingRequired(deviceID: device.id))
            }
            return
        }

        // Field 41: pairing_secret_ack -> paired!
        if fields[41] != nil {
            if let cont = pendingPairingAckContinuation {
                pendingPairingAckContinuation = nil
                cont.resume(returning: .success)
            } else if let device = activeDevice {
                KeychainStore.saveToken("paired_v2", for: Self.pairedMarkerKey(for: device))
                emit(.tokenReceived(deviceID: device.id, token: "androidtv_v2_paired"))
                startRemoteSession(device: device, isReconnect: false)
            }
        }
    }

    private func handleRemoteSocketReady(generation gen: UInt64) {
        guard gen == self.generation, !isPairingMode else { return }
        // Wait for TV's remote_configure (field 1).
    }

    private func handleRemotePacket(generation gen: UInt64, data: Data) {
        guard gen == self.generation, !isPairingMode, let transport else { return }
        let fields = AndroidTVProtobuf.decodeTopLevelFields(data)

        // Field 1: remote_configure -> reply with our RemoteConfigure
        if fields[1] != nil {
            didReceiveRemoteConfigure = true
            let reply = AndroidTVProtobuf.remoteConfigureMessage(
                code1: 622,
                model: "iPhone",
                vendor: "Apple",
                packageName: "com.samsungremote.du8000",
                appVersion: "1.0.0"
            )
            transport.sendFrame(reply)
            return
        }

        // Field 2: remote_set_active -> reply with RemoteSetActive -> READY!
        if fields[2] != nil {
            let activeReply = AndroidTVProtobuf.remoteSetActiveMessage(active: 622)
            transport.sendFrame(activeReply)
            reconnectAttempt = 0
            if !isRemoteReady {
                isRemoteReady = true
                emit(.statusChanged(.connected))
            }
            return
        }

        // Field 8: remote_ping_request -> reply immediately with remote_ping_response
        if let pingBytes = fields[8]?.firstData {
            let pingFields = AndroidTVProtobuf.decodeTopLevelFields(pingBytes)
            let val1 = pingFields[1]?.firstVarint ?? 0
            let pong = AndroidTVProtobuf.remotePingResponseMessage(val1: val1)
            transport.sendFrame(pong)
            return
        }

        // Field 20: remote_ime_key_inject -> track IME counters for text editing
        if let imeBytes = fields[20]?.firstData {
            let imeFields = AndroidTVProtobuf.decodeTopLevelFields(imeBytes)
            if let textFieldBytes = imeFields[2]?.firstData {
                let statusFields = AndroidTVProtobuf.decodeTopLevelFields(textFieldBytes)
                if let c = statusFields[1]?.firstVarint {
                    fieldCounter = Int32(truncatingIfNeeded: c)
                }
                if let valData = statusFields[2]?.firstData,
                   let str = String(data: valData, encoding: .utf8) {
                    currentFieldText = str
                }
            }
        }
    }

    private func checkHandshakeTimeout(generation gen: UInt64) {
        guard gen == self.generation, !isPairingMode, !didReceiveRemoteConfigure, let device = activeDevice else { return }
        // Remote port :6466 connected TCP but TV rejected or ignored untrusted cert -> start pairing on :6467!
        KeychainStore.deleteToken(for: Self.pairedMarkerKey(for: device))
        startPairingSession(device: device)
    }

    private func handleSocketClosed(generation gen: UInt64, wasPairing: Bool, errorDescription: String?) {
        guard gen == self.generation else { return }

        if wasPairing {
            if let cont = pendingPairingAckContinuation {
                pendingPairingAckContinuation = nil
                cont.resume(returning: .failed(errorDescription ?? "Соединение с ТВ прервано"))
            }
            isPairingMode = false
            emit(.statusChanged(.disconnected))
            return
        }

        let wasReady = isRemoteReady
        isRemoteReady = false
        transport = nil

        guard shouldAutoReconnect, let device = activeDevice else {
            emit(.statusChanged(.disconnected))
            return
        }

        // If :6466 dropped immediately BEFORE completing remote_configure, TV probably needs fresh pairing on :6467!
        if !wasReady && !didReceiveRemoteConfigure {
            KeychainStore.deleteToken(for: Self.pairedMarkerKey(for: device))
            startPairingSession(device: device)
            return
        }

        reconnectAttempt += 1
        let delay = min(pow(1.6, Double(min(reconnectAttempt - 1, 5))), 12.0)
        emit(.statusChanged(.reconnecting(attempt: reconnectAttempt)))

        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await self?.attemptReconnect(device: device)
        }
    }

    private func attemptReconnect(device: TVDevice) {
        guard shouldAutoReconnect, activeDevice?.id == device.id else { return }
        startRemoteSession(device: device, isReconnect: true)
    }

    private func timeoutPendingPairingAck() {
        if let cont = pendingPairingAckContinuation {
            pendingPairingAckContinuation = nil
            cont.resume(returning: .failed("ТВ не ответил на подтверждение кода. Попробуйте ещё раз."))
        }
    }

    private func tearDown(resetReconnect: Bool) {
        monitorTask?.cancel()
        monitorTask = nil
        if resetReconnect {
            reconnectTask?.cancel()
            reconnectTask = nil
        }
        if let cont = pendingPairingAckContinuation {
            pendingPairingAckContinuation = nil
            cont.resume(returning: .failed("Отменено"))
        }
        transport?.stop()
        transport = nil
        isPairingMode = false
        isRemoteReady = false
        didReceiveRemoteConfigure = false
    }

    private func emit(_ event: WebSocketClientEvent) {
        onEvent(event)
    }

    private static func pairedMarkerKey(for device: TVDevice) -> String {
        "androidtv_paired_\(device.ipAddress)"
    }
}

// MARK: - Swift 6 Queue-Confined Mutual TLS Transport

private final class AndroidTVTransport: @unchecked Sendable {
    private let ip: String
    private let port: UInt16
    private let queue = DispatchQueue(label: "com.samsungremote.androidtv.transport", qos: .userInitiated)

    private let onReady: @Sendable (Data?, Data?) -> Void
    private let onPacket: @Sendable (Data) -> Void
    private let onDisconnect: @Sendable (String?) -> Void

    private var connection: NWConnection?
    private var receiveBuffer = Data()
    private var capturedServerModulus: Data?
    private var capturedServerExponent: Data?
    private var stopped = false

    init(
        ip: String,
        port: UInt16,
        onReady: @escaping @Sendable (Data?, Data?) -> Void,
        onPacket: @escaping @Sendable (Data) -> Void,
        onDisconnect: @escaping @Sendable (String?) -> Void
    ) {
        self.ip = ip
        self.port = port
        self.onReady = onReady
        self.onPacket = onPacket
        self.onDisconnect = onDisconnect
    }

    func start() {
        queue.async { [weak self] in
            guard let self, !self.stopped else { return }

            guard let identityBundle = AndroidTVIdentityStore.loadOrCreateIdentity() else {
                self.notifyDisconnect(reason: "Не удалось загрузить TLS-сертификат")
                return
            }

            let tlsOptions = NWProtocolTLS.Options()
            if let secIdentity = sec_identity_create(identityBundle.identity) {
                sec_protocol_options_set_local_identity(tlsOptions.securityProtocolOptions, secIdentity)
            }
            sec_protocol_options_set_min_tls_protocol_version(tlsOptions.securityProtocolOptions, .TLSv12)
            sec_protocol_options_set_verify_block(
                tlsOptions.securityProtocolOptions,
                { [weak self] _, trustRef, complete in
                    let trust = sec_trust_copy_ref(trustRef).takeRetainedValue()
                    if let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
                       let leaf = chain.first,
                       let pubKey = SecCertificateCopyKey(leaf),
                       let pubDERCF = SecKeyCopyExternalRepresentation(pubKey, nil),
                       let parsed = AndroidTVIdentityStore.parseRSAPublicKeyDER(pubDERCF as Data) {
                        self?.capturedServerModulus = parsed.modulus
                        self?.capturedServerExponent = parsed.exponent
                    }
                    complete(true)
                },
                self.queue
            )

            let tcpOptions = NWProtocolTCP.Options()
            tcpOptions.connectionTimeout = 5
            let params = NWParameters(tls: tlsOptions, tcp: tcpOptions)

            guard let nwPort = NWEndpoint.Port(rawValue: self.port) else {
                self.notifyDisconnect(reason: "Некорректный порт")
                return
            }
            let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(self.ip), port: nwPort)
            let conn = NWConnection(to: endpoint, using: params)
            self.connection = conn

            conn.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    let sMod = self.capturedServerModulus
                    let sExp = self.capturedServerExponent
                    self.onReady(sMod, sExp)
                    self.readNextChunk()
                case .failed(let error):
                    self.notifyDisconnect(reason: error.localizedDescription)
                case .cancelled:
                    self.notifyDisconnect(reason: nil)
                default:
                    break
                }
            }
            conn.start(queue: self.queue)
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.stopped = true
            self.connection?.cancel()
            self.connection = nil
        }
    }

    func sendFrame(_ protobufPayload: Data) {
        let framed = AndroidTVProtobuf.lengthPrefixed(protobufPayload)
        queue.async { [weak self] in
            guard let self, !self.stopped, let conn = self.connection else { return }
            conn.send(content: framed, completion: .contentProcessed { _ in })
        }
    }

    private func readNextChunk() {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self, !self.stopped else { return }
            if let data, !data.isEmpty {
                self.receiveBuffer.append(data)
                self.drainCompleteFrames()
            }
            if let error {
                self.notifyDisconnect(reason: error.localizedDescription)
                return
            }
            if isComplete {
                self.notifyDisconnect(reason: "ТВ закрыл соединение")
                return
            }
            self.readNextChunk()
        }
    }

    private func drainCompleteFrames() {
        while let frame = AndroidTVProtobuf.popLengthPrefixedFrame(from: &receiveBuffer) {
            onPacket(frame)
        }
    }

    private func notifyDisconnect(reason: String?) {
        guard !stopped else { return }
        stopped = true
        connection?.cancel()
        connection = nil
        onDisconnect(reason)
    }
}

// MARK: - Self-Signed RSA-2048 Client Identity & Keychain Manager

private enum AndroidTVIdentityStore {
    private static let lock = NSLock()
    private static let keyTag = Data("com.samsungremote.androidtv.client.rsa2048.v1".utf8)
    private static let certLabel = "TVRemote AndroidTV Client v1"

    struct IdentityBundle {
        let identity: SecIdentity
        let modulus: Data
        let exponent: Data
    }

    struct PublicComponents: Sendable {
        let modulus: Data
        let exponent: Data
    }

    static func loadOrCreatePublicComponents() -> PublicComponents? {
        guard let bundle = loadOrCreateIdentity() else { return nil }
        return PublicComponents(modulus: bundle.modulus, exponent: bundle.exponent)
    }

    static func loadOrCreateIdentity() -> IdentityBundle? {
        lock.lock()
        defer { lock.unlock() }

        if let existing = loadExistingIdentity() {
            return existing
        }

        // Remove any partial leftover items before fresh generation.
        SecItemDelete([
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: keyTag
        ] as CFDictionary)
        SecItemDelete([
            kSecClass as String: kSecClassCertificate,
            kSecAttrLabel as String: certLabel
        ] as CFDictionary)

        let keyParams: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits as String: 2048,
            kSecPrivateKeyAttrs as String: [
                kSecAttrIsPermanent as String: true,
                kSecAttrApplicationTag as String: keyTag,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            ]
        ]

        var keyError: Unmanaged<CFError>?
        guard let privateKey = SecKeyCreateRandomKey(keyParams as CFDictionary, &keyError),
              let publicKey = SecKeyCopyPublicKey(privateKey),
              let pubDERCF = SecKeyCopyExternalRepresentation(publicKey, nil) else {
            return nil
        }
        let pubDER = pubDERCF as Data
        guard let rsaComponents = parseRSAPublicKeyDER(pubDER),
              let certDER = buildSelfSignedX509Certificate(publicKeyPKCS1DER: pubDER, privateKey: privateKey),
              let certificate = SecCertificateCreateWithData(nil, certDER as CFData) else {
            return nil
        }

        let certAddQuery: [String: Any] = [
            kSecClass as String: kSecClassCertificate,
            kSecValueRef as String: certificate,
            kSecAttrLabel as String: certLabel
        ]
        let status = SecItemAdd(certAddQuery as CFDictionary, nil)
        guard status == errSecSuccess || status == errSecDuplicateItem else {
            return nil
        }

        guard let identity = findMatchingIdentity(for: certDER) else {
            return nil
        }

        return IdentityBundle(
            identity: identity,
            modulus: rsaComponents.modulus,
            exponent: rsaComponents.exponent
        )
    }

    private static func loadExistingIdentity() -> IdentityBundle? {
        let certQuery: [String: Any] = [
            kSecClass as String: kSecClassCertificate,
            kSecAttrLabel as String: certLabel,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnRef as String: true
        ]
        var certItem: CFTypeRef?
        guard SecItemCopyMatching(certQuery as CFDictionary, &certItem) == errSecSuccess,
              let certRef = certItem,
              CFGetTypeID(certRef) == SecCertificateGetTypeID() else {
            return nil
        }
        let certificate = unsafeDowncast(certRef, to: SecCertificate.self)
        let certDER = SecCertificateCopyData(certificate) as Data

        guard let identity = findMatchingIdentity(for: certDER),
              let pubKey = SecCertificateCopyKey(certificate),
              let pubDERCF = SecKeyCopyExternalRepresentation(pubKey, nil),
              let rsa = parseRSAPublicKeyDER(pubDERCF as Data) else {
            return nil
        }

        return IdentityBundle(identity: identity, modulus: rsa.modulus, exponent: rsa.exponent)
    }

    private static func findMatchingIdentity(for targetCertDER: Data) -> SecIdentity? {
        let idQuery: [String: Any] = [
            kSecClass as String: kSecClassIdentity,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnRef as String: true
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(idQuery as CFDictionary, &result) == errSecSuccess,
              let identities = result as? [SecIdentity] else {
            return nil
        }

        for candidate in identities {
            var certRef: SecCertificate?
            if SecIdentityCopyCertificate(candidate, &certRef) == errSecSuccess,
               let certRef,
               (SecCertificateCopyData(certRef) as Data) == targetCertDER {
                return candidate
            }
        }
        return nil
    }

    // Parses PKCS#1 RSAPublicKey DER: SEQUENCE { INTEGER modulus, INTEGER exponent }
    static func parseRSAPublicKeyDER(_ der: Data) -> (modulus: Data, exponent: Data)? {
        var idx = der.startIndex
        guard readTagAndLength(der, idx: &idx, expectedTag: 0x30) != nil,
              let rawMod = readTLVContent(der, idx: &idx, expectedTag: 0x02),
              let rawExp = readTLVContent(der, idx: &idx, expectedTag: 0x02) else {
            return nil
        }
        return (stripLeadingZeros(rawMod), stripLeadingZeros(rawExp))
    }

    private static func stripLeadingZeros(_ data: Data) -> Data {
        var trimmed = data
        while trimmed.first == 0x00 && trimmed.count > 1 {
            trimmed.removeFirst()
        }
        return trimmed
    }

    private static func readTagAndLength(_ data: Data, idx: inout Data.Index, expectedTag: UInt8) -> Int? {
        guard idx < data.endIndex, data[idx] == expectedTag else { return nil }
        idx = data.index(after: idx)
        guard idx < data.endIndex else { return nil }
        let firstLen = Int(data[idx])
        idx = data.index(after: idx)
        if firstLen < 0x80 {
            return firstLen
        }
        let numBytes = firstLen & 0x7F
        guard numBytes > 0, numBytes <= 4, data.distance(from: idx, to: data.endIndex) >= numBytes else { return nil }
        var length = 0
        for _ in 0..<numBytes {
            length = (length << 8) | Int(data[idx])
            idx = data.index(after: idx)
        }
        return length
    }

    private static func readTLVContent(_ data: Data, idx: inout Data.Index, expectedTag: UInt8) -> Data? {
        guard let len = readTagAndLength(data, idx: &idx, expectedTag: expectedTag),
              len >= 0,
              data.distance(from: idx, to: data.endIndex) >= len else {
            return nil
        }
        let end = data.index(idx, offsetBy: len)
        let slice = data[idx..<end]
        idx = end
        return Data(slice)
    }

    private static func buildSelfSignedX509Certificate(publicKeyPKCS1DER: Data, privateKey: SecKey) -> Data? {
        let oidSha256WithRSA = Data([0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x0B])
        let oidRSAEncryption = Data([0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01])
        let oidCommonName = Data([0x06, 0x03, 0x55, 0x04, 0x03])
        let derNull = Data([0x05, 0x00])

        let algSha256RSA = derSequence(oidSha256WithRSA + derNull)
        let algRSA = derSequence(oidRSAEncryption + derNull)

        let version = derTLV(tag: 0xA0, content: derInteger(Data([0x02])))
        var serialBytes = [UInt8](repeating: 0, count: 8)
        _ = SecRandomCopyBytes(kSecRandomDefault, serialBytes.count, &serialBytes)
        serialBytes[0] &= 0x7F
        if serialBytes[0] == 0 { serialBytes[0] = 0x01 }
        let serial = derInteger(Data(serialBytes))

        let cnAttr = derSequence(oidCommonName + derTLV(tag: 0x0C, content: Data("TVRemote".utf8)))
        let rdnName = derSequence(derTLV(tag: 0x31, content: cnAttr))

        let validity = derSequence(
            derTLV(tag: 0x17, content: Data("240101000000Z".utf8)) +
            derTLV(tag: 0x17, content: Data("490101000000Z".utf8))
        )

        let spki = derSequence(algRSA + derBitString(publicKeyPKCS1DER))
        let tbs = derSequence(version + serial + algSha256RSA + rdnName + validity + rdnName + spki)

        var signErr: Unmanaged<CFError>?
        guard let signatureCF = SecKeyCreateSignature(
            privateKey,
            .rsaSignatureMessagePKCS1v15SHA256,
            tbs as CFData,
            &signErr
        ) else {
            return nil
        }
        let signature = signatureCF as Data

        return derSequence(tbs + algSha256RSA + derBitString(signature))
    }

    private static func derLength(_ count: Int) -> Data {
        if count < 0x80 {
            return Data([UInt8(count)])
        }
        var value = count
        var bytes: [UInt8] = []
        while value > 0 {
            bytes.append(UInt8(value & 0xFF))
            value >>= 8
        }
        bytes.reverse()
        return Data([UInt8(0x80 | bytes.count)] + bytes)
    }

    private static func derTLV(tag: UInt8, content: Data) -> Data {
        var out = Data([tag])
        out.append(derLength(content.count))
        out.append(content)
        return out
    }

    private static func derSequence(_ content: Data) -> Data {
        derTLV(tag: 0x30, content: content)
    }

    private static func derInteger(_ raw: Data) -> Data {
        var normalized = stripLeadingZeros(raw)
        if let first = normalized.first, (first & 0x80) != 0 {
            normalized.insert(0x00, at: 0)
        }
        return derTLV(tag: 0x02, content: normalized)
    }

    private static func derBitString(_ content: Data) -> Data {
        var payload = Data([0x00])
        payload.append(content)
        return derTLV(tag: 0x03, content: payload)
    }
}

// MARK: - Minimal Protobuf Wire Codec for Android TV Remote v2

private enum AndroidTVProtobuf {
    struct FieldBucket {
        var varints: [UInt64] = []
        var bytesList: [Data] = []
        var firstVarint: UInt64? { varints.first }
        var firstData: Data? { bytesList.first }
    }

    static func lengthPrefixed(_ payload: Data) -> Data {
        var out = Data()
        appendVarint(UInt64(payload.count), to: &out)
        out.append(payload)
        return out
    }

    static func popLengthPrefixedFrame(from buffer: inout Data) -> Data? {
        var idx = buffer.startIndex
        guard let lengthU64 = readVarint(from: buffer, idx: &idx) else { return nil }
        let length = Int(lengthU64)
        guard length >= 0, length < 2_097_152 else {
            buffer.removeAll()
            return nil
        }
        guard buffer.distance(from: idx, to: buffer.endIndex) >= length else { return nil }
        let end = buffer.index(idx, offsetBy: length)
        let payload = Data(buffer[idx..<end])
        buffer.removeFirst(buffer.distance(from: buffer.startIndex, to: end))
        return payload
    }

    static func decodeTopLevelFields(_ data: Data) -> [Int: FieldBucket] {
        var idx = data.startIndex
        let end = data.endIndex
        var result: [Int: FieldBucket] = [:]

        while idx < end {
            guard let tag = readVarint(from: data, idx: &idx) else { break }
            let fieldNumber = Int(tag >> 3)
            let wireType = Int(tag & 0x07)

            switch wireType {
            case 0:
                guard let v = readVarint(from: data, idx: &idx) else { return result }
                result[fieldNumber, default: FieldBucket()].varints.append(v)
            case 2:
                guard let lenU64 = readVarint(from: data, idx: &idx) else { return result }
                let len = Int(lenU64)
                guard len >= 0, data.distance(from: idx, to: end) >= len else { return result }
                let sliceEnd = data.index(idx, offsetBy: len)
                result[fieldNumber, default: FieldBucket()].bytesList.append(Data(data[idx..<sliceEnd]))
                idx = sliceEnd
            case 1:
                guard data.distance(from: idx, to: end) >= 8 else { return result }
                idx = data.index(idx, offsetBy: 8)
            case 5:
                guard data.distance(from: idx, to: end) >= 4 else { return result }
                idx = data.index(idx, offsetBy: 4)
            default:
                return result
            }
        }
        return result
    }

    // MARK: PairingMessage Builders

    static func pairingRequestMessage(serviceName: String, clientName: String) -> Data {
        var inner = Data()
        appendStringField(1, serviceName, to: &inner)
        appendStringField(2, clientName, to: &inner)

        var outer = Data()
        appendVarintField(1, 2, to: &outer)    // protocol_version = 2
        appendVarintField(2, 200, to: &outer)  // STATUS_OK = 200
        appendBytesField(10, inner, to: &outer) // pairing_request = 10
        return outer
    }

    static func pairingOptionMessage() -> Data {
        var encoding = Data()
        appendVarintField(1, 3, to: &encoding) // ENCODING_TYPE_HEXADECIMAL = 3
        appendVarintField(2, 6, to: &encoding) // symbol_length = 6

        var option = Data()
        appendBytesField(1, encoding, to: &option) // input_encodings = 1
        appendVarintField(3, 1, to: &option)       // preferred_role = ROLE_TYPE_INPUT (1)

        var outer = Data()
        appendVarintField(1, 2, to: &outer)
        appendVarintField(2, 200, to: &outer)
        appendBytesField(20, option, to: &outer) // pairing_option = 20
        return outer
    }

    static func pairingConfigurationMessage() -> Data {
        var encoding = Data()
        appendVarintField(1, 3, to: &encoding) // ENCODING_TYPE_HEXADECIMAL = 3
        appendVarintField(2, 6, to: &encoding) // symbol_length = 6

        var config = Data()
        appendBytesField(1, encoding, to: &config) // encoding = 1
        appendVarintField(2, 1, to: &config)       // client_role = ROLE_TYPE_INPUT (1)

        var outer = Data()
        appendVarintField(1, 2, to: &outer)
        appendVarintField(2, 200, to: &outer)
        appendBytesField(30, config, to: &outer) // pairing_configuration = 30
        return outer
    }

    static func pairingSecretMessage(secret: Data) -> Data {
        var inner = Data()
        appendBytesField(1, secret, to: &inner)

        var outer = Data()
        appendVarintField(1, 2, to: &outer)
        appendVarintField(2, 200, to: &outer)
        appendBytesField(40, inner, to: &outer) // pairing_secret = 40
        return outer
    }

    // MARK: RemoteMessage Builders

    static func remoteConfigureMessage(
        code1: Int32,
        model: String,
        vendor: String,
        packageName: String,
        appVersion: String
    ) -> Data {
        var deviceInfo = Data()
        appendStringField(1, model, to: &deviceInfo)
        appendStringField(2, vendor, to: &deviceInfo)
        appendVarintField(3, 1, to: &deviceInfo)
        appendStringField(4, "1", to: &deviceInfo)
        appendStringField(5, packageName, to: &deviceInfo)
        appendStringField(6, appVersion, to: &deviceInfo)

        var config = Data()
        appendVarintField(1, UInt64(bitPattern: Int64(code1)), to: &config)
        appendBytesField(2, deviceInfo, to: &config)

        var outer = Data()
        appendBytesField(1, config, to: &outer) // remote_configure = 1
        return outer
    }

    static func remoteSetActiveMessage(active: Int32) -> Data {
        var inner = Data()
        appendVarintField(1, UInt64(bitPattern: Int64(active)), to: &inner)

        var outer = Data()
        appendBytesField(2, inner, to: &outer) // remote_set_active = 2
        return outer
    }

    static func remotePingResponseMessage(val1: UInt64) -> Data {
        var inner = Data()
        appendVarintField(1, val1, to: &inner)

        var outer = Data()
        appendBytesField(9, inner, to: &outer) // remote_ping_response = 9
        return outer
    }

    static func remoteKeyInject(keyCode: Int32, direction: Int32) -> Data {
        var inner = Data()
        appendVarintField(1, UInt64(bitPattern: Int64(keyCode)), to: &inner)
        appendVarintField(2, UInt64(bitPattern: Int64(direction)), to: &inner)

        var outer = Data()
        appendBytesField(10, inner, to: &outer) // remote_key_inject = 10
        return outer
    }

    static func remoteImeBatchEdit(
        imeCounter: Int32,
        fieldCounter: Int32,
        replaceStart: Int32,
        replaceEnd: Int32,
        newValue: String
    ) -> Data {
        var imeObject = Data()
        appendVarintField(1, UInt64(bitPattern: Int64(replaceStart)), to: &imeObject)
        appendVarintField(2, UInt64(bitPattern: Int64(replaceEnd)), to: &imeObject)
        appendStringField(3, newValue, to: &imeObject)

        var editInfo = Data()
        appendVarintField(1, 1, to: &editInfo) // insert = 1
        appendBytesField(2, imeObject, to: &editInfo)

        var batch = Data()
        appendVarintField(1, UInt64(bitPattern: Int64(imeCounter)), to: &batch)
        appendVarintField(2, UInt64(bitPattern: Int64(fieldCounter)), to: &batch)
        appendBytesField(3, editInfo, to: &batch)

        var outer = Data()
        appendBytesField(21, batch, to: &outer) // remote_ime_batch_edit = 21
        return outer
    }

    static func remoteAppLinkLaunchRequest(appLink: String) -> Data {
        var inner = Data()
        appendStringField(1, appLink, to: &inner)

        var outer = Data()
        appendBytesField(90, inner, to: &outer) // remote_app_link_launch_request = 90
        return outer
    }

    // MARK: Wire Primitives

    private static func appendVarintField(_ field: Int, _ value: UInt64, to data: inout Data) {
        appendVarint(UInt64((field << 3) | 0), to: &data)
        appendVarint(value, to: &data)
    }

    private static func appendStringField(_ field: Int, _ value: String, to data: inout Data) {
        appendBytesField(field, Data(value.utf8), to: &data)
    }

    private static func appendBytesField(_ field: Int, _ bytes: Data, to data: inout Data) {
        appendVarint(UInt64((field << 3) | 2), to: &data)
        appendVarint(UInt64(bytes.count), to: &data)
        data.append(bytes)
    }

    private static func appendVarint(_ value: UInt64, to data: inout Data) {
        var v = value
        while v >= 0x80 {
            data.append(UInt8((v & 0x7F) | 0x80))
            v >>= 7
        }
        data.append(UInt8(v))
    }

    private static func readVarint(from data: Data, idx: inout Data.Index) -> UInt64? {
        var shift: UInt64 = 0
        var value: UInt64 = 0
        while idx < data.endIndex {
            let b = data[idx]
            idx = data.index(after: idx)
            value |= UInt64(b & 0x7F) << shift
            if (b & 0x80) == 0 {
                return value
            }
            shift += 7
            if shift >= 64 { return nil }
        }
        return nil
    }
}

private enum AndroidTVKeyCode {
    static func keyCode(for key: RemoteKey) -> Int32? {
        switch key {
        case .power: return 26            // KEYCODE_POWER
        case .up: return 19               // KEYCODE_DPAD_UP
        case .down: return 20             // KEYCODE_DPAD_DOWN
        case .left: return 21             // KEYCODE_DPAD_LEFT
        case .right: return 22            // KEYCODE_DPAD_RIGHT
        case .enter: return 23            // KEYCODE_DPAD_CENTER
        case .back: return 4              // KEYCODE_BACK
        case .home: return 3              // KEYCODE_HOME
        case .menu: return 82             // KEYCODE_MENU
        case .exit: return 4              // KEYCODE_BACK
        case .volumeUp: return 24         // KEYCODE_VOLUME_UP
        case .volumeDown: return 25       // KEYCODE_VOLUME_DOWN
        case .mute: return 164            // KEYCODE_VOLUME_MUTE
        case .channelUp: return 166       // KEYCODE_CHANNEL_UP
        case .channelDown: return 167     // KEYCODE_CHANNEL_DOWN
        case .channelList: return 172     // KEYCODE_GUIDE
        case .play: return 126            // KEYCODE_MEDIA_PLAY
        case .pause: return 127           // KEYCODE_MEDIA_PAUSE
        case .playBack: return 85         // KEYCODE_MEDIA_PLAY_PAUSE
        case .stop: return 86             // KEYCODE_MEDIA_STOP
        case .rewind: return 89           // KEYCODE_MEDIA_REWIND
        case .fastForward: return 90      // KEYCODE_MEDIA_FAST_FORWARD
        case .source: return 178          // KEYCODE_TV_INPUT
        case .info: return 165            // KEYCODE_INFO
        case .guide: return 172           // KEYCODE_GUIDE
        }
    }
}

private extension Data {
    init?(androidTVHexString: String) {
        let chars = Array(androidTVHexString)
        guard chars.count % 2 == 0 else { return nil }
        var bytes = Data()
        bytes.reserveCapacity(chars.count / 2)
        var i = 0
        while i < chars.count {
            let pair = String([chars[i], chars[i + 1]])
            guard let byte = UInt8(pair, radix: 16) else { return nil }
            bytes.append(byte)
            i += 2
        }
        self = bytes
    }
}
