import Foundation
import Network
import Security
import CryptoKit

/// Main-queue, single-peer transport. A random pairing secret authenticates TLS
/// and the v2 ephemeral handshake. Application records have forward secrecy
/// against later disclosure of that pairing secret (not endpoint compromise).
final class Wire {
    var onMessage: (Data) -> Void = { _ in }
    var onState: (String) -> Void = { _ in }
    var onConnected: (Bool) -> Void = { _ in }
    /// Emitted once after session/listener failure cleanup, never for rejected host candidates or close().
    var onFailure: () -> Void = {}
    /// Available before onConnected(true), only after mutual key confirmation.
    private(set) var pairingKey: String?
    private(set) var verificationCode = ""

    #if WIRE_TEST
    var testPort: NWEndpoint.Port? { listener?.port }
    static var voicePorts = [String: NWEndpoint.Port]()
    static var useVoicePorts = false
    static var testJoinPort: NWEndpoint.Port?
    // Independent test listeners for the per-pair settings channels.
    var settingsTest = false
    static var settingsPorts = [String: NWEndpoint.Port]()
    var rejected: (String) -> Void = { _ in }
    #endif
    private var candidates: [UUID: Wire] = [:]
    private var authenticatedPeer: Wire?
    private var admission = HandshakeAdmission()
    private var discoveryTimer: DispatchWorkItem?
    private var listener: NWListener?
    private var browser: NWBrowser?
    private var connection: NWConnection?
    private var channel: SecureChannel?
    private var deadline: DispatchWorkItem?
    private var frameDeadline: DispatchWorkItem?
    private var ready = false
    private var isFailing = false
    private var generation = UUID()
    private var queuedBytes = 0
    private static let queueLimit = 256 * 1024
    private static let serviceType = "_vremic._tcp"

    init() {}

    deinit {
        discoveryTimer?.cancel()
        deadline?.cancel()
        frameDeadline?.cancel()
        browser?.cancel()
        listener?.cancel()
        connection?.cancel()
    }

    func host(code: String, rotating: Bool = false) {
        dispatchPrecondition(condition: .onQueue(.main))
        close()
        guard valid(code) else { return }
        let token = generation
        do {
            let listenerParameters = Self.parameters(code: code)
            #if WIRE_TEST
            listenerParameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            #endif
            let server = try NWListener(using: listenerParameters)
            listener = server
            #if !WIRE_TEST
            server.service = NWListener.Service(name: Self.serviceName(code, rotating: rotating), type: Self.serviceType)
            if rotating { refreshDiscovery(server, code: code, token: token) }
            #endif
            server.stateUpdateHandler = { [weak self] state in
                guard let self, self.generation == token else { return }
                switch state {
                case .ready:
                    #if WIRE_TEST
                    if self.settingsTest { Self.settingsPorts[code] = self.listener?.port }
                    else { Self.testJoinPort = self.listener?.port; Self.voicePorts[code] = self.listener?.port }
                    #endif
                    self.onState("iPhone 연결을 기다리는 중")
                case .failed, .waiting:
                    self.fail("로컬 네트워크를 열 수 없습니다. 네트워크 권한을 확인하세요.")
                default: break
                }
            }
            server.newConnectionHandler = { [weak self] incoming in
                guard let self, self.generation == token, self.authenticatedPeer == nil,
                      self.admission.admit(at: Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000,
                                           pending: self.candidates.count) else {
                    incoming.cancel(); return
                }
                self.acceptCandidate(incoming, token: token, code: code)
            }
            server.start(queue: .main)
        } catch { fail("연결을 준비하지 못했습니다.") }
    }

    func join(code: String) {
        dispatchPrecondition(condition: .onQueue(.main))
        close()
        guard valid(code) else { return }
        let token = generation
        #if WIRE_TEST
        guard let port = settingsTest ? Self.settingsPorts[code] : (Self.useVoicePorts ? Self.voicePorts[code] : Self.testJoinPort) else { fail("테스트 연결 포트가 없습니다."); return }
        attach(NWConnection(host: "127.0.0.1", port: port, using: Self.parameters(code: code)), token: token, role: .join, code: code)
        return
        #else
        let search = NWBrowser(for: .bonjour(type: Self.serviceType, domain: nil), using: .tcp)
        browser = search
        onState("같은 네트워크의 Mac을 찾는 중")
        search.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self, self.generation == token, self.connection == nil else { return }
            guard let result = results.first(where: {
                if case let .service(name, _, _, _) = $0.endpoint { return Self.matchesService(name, code: code) }
                return false
            }) else { return }
            self.browser?.cancel()
            self.browser = nil
            self.attach(NWConnection(to: result.endpoint, using: Self.parameters(code: code)), token: token, role: .join, code: code)
        }
        search.stateUpdateHandler = { [weak self] state in
            guard let self, self.generation == token, self.browser != nil else { return }
            switch state {
            case .failed, .waiting:
                self.fail("Mac을 찾지 못했습니다. 로컬 네트워크 권한을 확인하세요.")
            default: break
            }
        }
        search.start(queue: .main)
        armDeadline(token: token, seconds: 20)
        #endif
    }

    func send(_ data: Data) {
        dispatchPrecondition(condition: .onQueue(.main))
        if let authenticatedPeer { authenticatedPeer.send(data); return }
        guard ready, let connection, let channel else { return }
        guard data.count <= SecureChannel.maximumPlaintext else { fail("전송할 데이터가 너무 큽니다."); return }
        do { sendFrame(try channel.seal(data), peer: connection, token: generation) }
        catch { fail("데이터 암호화에 실패해 연결을 종료했습니다.") }
    }

    func close() {
        dispatchPrecondition(condition: .onQueue(.main))
        generation = UUID()
        discoveryTimer?.cancel(); discoveryTimer = nil
        let pending = Array(candidates.values)
        candidates.removeAll()
        let active = authenticatedPeer
        authenticatedPeer = nil
        pending.forEach { $0.close() }
        active?.close()
        admission = HandshakeAdmission()
        deadline?.cancel(); deadline = nil
        frameDeadline?.cancel(); frameDeadline = nil
        browser?.cancel(); browser = nil
        listener?.cancel(); listener = nil
        connection?.cancel(); connection = nil
        channel = nil
        pairingKey = nil
        verificationCode = ""
        queuedBytes = 0
        ready = false
        onConnected(false)
    }

    private func valid(_ code: String) -> Bool {
        guard code.utf8.count >= 16, code.utf8.count <= 256 else {
            onState("16자 이상의 연결 코드를 입력하세요."); return false
        }
        return true
    }

    // Legacy discovery remains the default until both authenticated peers explicitly
    // negotiate rotating discovery. Publishing a legacy alias would defeat privacy.
    static func serviceName(_ code: String, rotating: Bool = false, now: TimeInterval = Date().timeIntervalSince1970) -> String {
        let label = rotating ? "discovery rotating v1:\(Int64(floor(now / 300))):" : "discovery:"
        return "VoiceRemote-" + SHA256.hash(data: Data((label + code).utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    static func matchesService(_ name: String, code: String, now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        if name == serviceName(code) { return true }
        return [-300.0, 0, 300].contains { name == serviceName(code, rotating: true, now: now + $0) }
    }

    private func refreshDiscovery(_ server: NWListener, code: String, token: UUID) {
        let work = DispatchWorkItem { [weak self, weak server] in
            guard let self, let server, self.generation == token, self.listener === server else { return }
            server.service = NWListener.Service(name: Self.serviceName(code, rotating: true), type: Self.serviceType)
            self.refreshDiscovery(server, code: code, token: token)
        }
        discoveryTimer = work
        let delay = 300 - Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 300) + 0.1
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func acceptCandidate(_ peer: NWConnection, token: UUID, code: String) {
        let id = UUID()
        let attempt = Wire()
        candidates[id] = attempt
        var lastState = "연결이 종료되었습니다. 다시 연결하세요."
        attempt.onState = { [weak self, weak attempt] message in
            lastState = message
            guard let self, let attempt, self.generation == token, self.authenticatedPeer === attempt else { return }
            self.onState(message)
        }
        attempt.onMessage = { [weak self, weak attempt] data in
            guard let self, let attempt, self.generation == token, self.authenticatedPeer === attempt else { return }
            self.onMessage(data)
        }
        attempt.onFailure = { [weak self, weak attempt] in
            guard let self, let attempt, self.generation == token else { return }
            if self.authenticatedPeer === attempt { self.fail(lastState) }
            else {
                self.candidates.removeValue(forKey: id)
                #if WIRE_TEST
                self.rejected(lastState)
                #endif
            }
        }
        attempt.onConnected = { [weak self, weak attempt] connected in
            guard connected, let self, let attempt, self.generation == token,
                  self.candidates[id] === attempt, self.authenticatedPeer == nil else { return }
            self.authenticatedPeer = attempt
            self.candidates.removeValue(forKey: id)
            let others = Array(self.candidates.values)
            self.candidates.removeAll()
            others.forEach { $0.close() }
            self.listener?.cancel(); self.listener = nil
            self.discoveryTimer?.cancel(); self.discoveryTimer = nil
            self.pairingKey = attempt.pairingKey
            self.verificationCode = attempt.verificationCode
            self.ready = true
            self.onState("보안 연결됨")
            guard self.generation == token else { return }
            self.onConnected(true)
        }
        attempt.attach(peer, token: attempt.generation, role: .host, code: code)
    }

    static func parameters(code: String) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        let key = Data(SHA256.hash(data: Data(("VoiceRemote TLS PSK v1:" + code).utf8)))
        let identity = Data("VoiceRemote-v1".utf8)
        key.withUnsafeBytes { keyBytes in
            identity.withUnsafeBytes { identityBytes in
                sec_protocol_options_add_pre_shared_key(options, DispatchData(bytes: keyBytes) as __DispatchData, DispatchData(bytes: identityBytes) as __DispatchData)
            }
        }
        // TLS is the outer PSK-authenticated layer. Mandatory v2 ephemeral key
        // agreement and AEAD below protect records even if this PSK later leaks.
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_append_tls_ciphersuite(options, tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!)
        sec_protocol_options_set_tls_tickets_enabled(options, false)
        sec_protocol_options_set_tls_resumption_enabled(options, false)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: tls, tcp: tcp)
        #if WIRE_TEST
        parameters.requiredInterfaceType = .loopback
        #else
        parameters.includePeerToPeer = true
        #if os(visionOS) || os(macOS)
        parameters.serviceClass = .interactiveVoice
        #endif
        #endif
        return parameters
    }

    private func attach(_ peer: NWConnection, token: UUID, role: SecureChannel.Role, code: String) {
        connection = peer
        channel = SecureChannel(role: role, code: code)
        onState("보안 연결 확인 중")
        peer.stateUpdateHandler = { [weak self, weak peer] state in
            guard let self, let peer, self.generation == token, self.connection === peer else { return }
            switch state {
            case .ready:
                guard let channel = self.channel else { return }
                self.sendFrame(channel.hello, peer: peer, token: token)
                self.receiveHeader(peer, token: token)
            case .failed, .cancelled, .waiting:
                self.fail("연결이 끊겼거나 코드가 다릅니다. 다시 연결하세요.")
            default: break
            }
        }
        // Covers TLS, ephemeral exchange, and confirmation, including silent peers.
        armDeadline(token: token, seconds: 10)
        peer.start(queue: .main)
    }

    private func sendFrame(_ data: Data, peer: NWConnection, token: UUID) {
        guard generation == token, connection === peer else { return }
        let size = data.count + 4
        guard size <= SecureChannel.maximumRecord + 4, queuedBytes + size <= Self.queueLimit else {
            fail("네트워크가 느려 연결을 종료했습니다. 다시 연결하세요."); return
        }
        queuedBytes += size
        let length = UInt32(data.count)
        var frame = Data([UInt8((length >> 24) & 255), UInt8((length >> 16) & 255), UInt8((length >> 8) & 255), UInt8(length & 255)])
        frame.append(data)
        peer.send(content: frame, completion: .contentProcessed { [weak self] error in
            guard let self, self.generation == token, self.connection === peer else { return }
            self.queuedBytes -= size
            if error != nil { self.fail("연결이 끊겼습니다. 다시 연결하세요.") }
        })
    }

    private func receiveHeader(_ peer: NWConnection, token: UUID, prefix: Data = Data()) {
        guard generation == token, connection === peer else { return }
        // Read the first byte promptly so partial headers also get a deadline.
        peer.receive(minimumIncompleteLength: 1, maximumLength: 4 - prefix.count) { [weak self] data, _, complete, error in
            guard let self, self.generation == token, self.connection === peer else { return }
            guard error == nil, let data, !data.isEmpty else { self.fail("연결이 종료되었습니다. 다시 연결하세요."); return }
            if prefix.isEmpty { self.armFrameDeadline(token: token) }
            let header = prefix + data
            guard !complete else { self.fail("연결이 종료되었습니다."); return }
            if header.count < 4 { self.receiveHeader(peer, token: token, prefix: header); return }
            let length = header.reduce(0) { ($0 << 8) | Int($1) }
            guard let channel = self.channel, length > 0, length <= channel.maximumInboundSize else {
                self.fail("올바르지 않은 데이터를 받아 연결을 종료했습니다."); return
            }
            peer.receive(minimumIncompleteLength: length, maximumLength: length) { [weak self] payload, _, ended, error in
                guard let self, self.generation == token, self.connection === peer else { return }
                guard error == nil, let payload, payload.count == length else { self.fail("연결이 종료되었습니다."); return }
                self.frameDeadline?.cancel(); self.frameDeadline = nil
                do {
                    if self.ready {
                        self.onMessage(try channel.open(payload))
                    } else {
                        if let response = try channel.receiveHandshake(payload) {
                            self.sendFrame(response, peer: peer, token: token)
                        }
                        guard self.generation == token, self.connection === peer else { return }
                        if channel.isReady {
                            self.deadline?.cancel(); self.deadline = nil
                            self.pairingKey = channel.pairingKey
                            self.verificationCode = channel.verificationCode
                            self.ready = true
                            self.onState("보안 연결됨")
                            guard self.generation == token, self.connection === peer else { return }
                            self.onConnected(true)
                        }
                    }
                } catch {
                    self.fail("보안 확인에 실패했습니다. 두 기기의 앱을 업데이트하고 다시 연결하세요."); return
                }
                guard self.generation == token, self.connection === peer else { return }
                if ended { self.fail("연결이 종료되었습니다.") }
                else { self.receiveHeader(peer, token: token) }
            }
        }
    }

    private func armDeadline(token: UUID, seconds: Double) {
        deadline?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == token, !self.ready else { return }
            self.fail("연결 시간이 초과되었습니다. 같은 네트워크와 코드를 확인하세요.")
        }
        deadline = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func armFrameDeadline(token: UUID) {
        frameDeadline?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == token else { return }
            self.fail("데이터 수신 시간이 초과되어 연결을 종료했습니다.")
        }
        frameDeadline = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: work)
    }

    private func fail(_ message: String) {
        guard !isFailing else { return }
        isFailing = true
        defer { isFailing = false }
        close()
        onState(message)
        onFailure()
    }
}

/// Fixed resource budget shared by all unauthenticated host attempts. Uses monotonic
/// time in production; explicit time permits offline boundary tests.
struct HandshakeAdmission {
    private var windowStart: TimeInterval?
    private var accepted = 0
    mutating func admit(at now: TimeInterval, pending: Int) -> Bool {
        if windowStart == nil || now - windowStart! >= 10 {
            windowStart = now
            accepted = 0
        }
        guard pending < 4, accepted < 12 else { return false }
        accepted += 1
        return true
    }
}

/// Mandatory, fixed-format protocol v2, independent of Network for focused tests.
/// A fresh X25519 private key is discarded after derivation. Separate HKDF labels
/// bind host/join roles, confirmations, traffic, enrollment and comparison codes.
final class SecureChannel {
    enum Role: UInt8 { case host = 0, join = 1
        var peer: Role { self == .host ? .join : .host }
    }
    enum Failure: Error { case invalidState, invalidMessage, authentication, exhausted }
    private enum State { case hello, confirmation, ready }
    static let maximumPlaintext = 16 * 1024
    static let maximumRecord = maximumPlaintext + 25
    private static let helloMagic = Data("VRH2".utf8)
    private static let finishMagic = Data("VRF2".utf8)
    private static let context = Data("VoiceRemote secure channel v2".utf8)

    let hello: Data
    private let role: Role
    private var state = State.hello
    private var ephemeral: Curve25519.KeyAgreement.PrivateKey?
    private var authenticationKey: SymmetricKey?
    private var sendKey: SymmetricKey?
    private var receiveKey: SymmetricKey?
    private var peerConfirmationKey: SymmetricKey?
    private var transcriptHash = Data()
    private var enrollment: String?
    private var comparison = ""
    private var sendSequence: UInt64 = 0
    private var receiveSequence: UInt64 = 0
    var isReady: Bool { state == .ready }
    var pairingKey: String? { isReady ? enrollment : nil }
    var verificationCode: String { isReady ? comparison : "" }
    var maximumInboundSize: Int {
        switch state { case .hello: return 101; case .confirmation: return 37; case .ready: return Self.maximumRecord }
    }

    init(role: Role, code: String) {
        self.role = role
        let privateKey = Curve25519.KeyAgreement.PrivateKey()
        ephemeral = privateKey
        let authKey = SymmetricKey(data: SHA256.hash(data: Data(("VoiceRemote handshake PSK v2:" + code).utf8)))
        authenticationKey = authKey
        // CryptoKit supplies a fresh 256-bit nonce from its secure random generator.
        let nonce = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let body = Self.helloMagic + Data([role.rawValue]) + privateKey.publicKey.rawRepresentation + nonce
        hello = body + Data(HMAC<SHA256>.authenticationCode(for: Self.context + body, using: authKey))
    }

    /// Returns our confirmation after a validated hello, nil after peer confirmation.
    func receiveHandshake(_ message: Data) throws -> Data? {
        switch state {
        case .hello:
            guard message.count == 101, message.prefix(4) == Self.helloMagic,
                  message[message.startIndex + 4] == role.peer.rawValue,
                  let authenticationKey, let ephemeral else { throw Failure.invalidMessage }
            let body = Data(message.prefix(69))
            guard HMAC<SHA256>.isValidAuthenticationCode(message.suffix(32), authenticating: Self.context + body, using: authenticationKey) else {
                throw Failure.authentication
            }
            let peerKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: message.dropFirst(5).prefix(32))
            let secret = try ephemeral.sharedSecretFromKeyAgreement(with: peerKey)
            let transcript = Self.context + (role == .host ? hello + message : message + hello)
            transcriptHash = Data(SHA256.hash(data: transcript))
            let salt = Data(HMAC<SHA256>.authenticationCode(for: transcript, using: authenticationKey))
            let master = secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt, sharedInfo: Self.context + Data(" master".utf8), outputByteCount: 32)
            self.ephemeral = nil
            self.authenticationKey = nil
            func derive(_ label: String, count: Int = 32) -> SymmetricKey {
                HKDF<SHA256>.deriveKey(inputKeyMaterial: master, salt: transcriptHash, info: Self.context + Data(label.utf8), outputByteCount: count)
            }
            sendKey = derive(" traffic \(role.rawValue)")
            receiveKey = derive(" traffic \(role.peer.rawValue)")
            peerConfirmationKey = derive(" confirmation \(role.peer.rawValue)")
            let confirmationKey = derive(" confirmation \(role.rawValue)")
            let enrollmentBytes = derive(" enrollment", count: 16).withUnsafeBytes { Array($0) }
            // RFC 9562 custom UUID (version 8); 122 secret-derived bits remain.
            var bytes = enrollmentBytes
            bytes[6] = (bytes[6] & 0x0f) | 0x80
            bytes[8] = (bytes[8] & 0x3f) | 0x80
            enrollment = UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7], bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15])).uuidString
            let comparisonNumber = derive(" comparison", count: 4).withUnsafeBytes { raw in raw.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) } }
            comparison = String(format: "%06u", comparisonNumber % 1_000_000)
            let finishBody = Self.finishMagic + Data([role.rawValue])
            state = .confirmation
            return finishBody + Data(HMAC<SHA256>.authenticationCode(for: Self.context + finishBody + transcriptHash, using: confirmationKey))
        case .confirmation:
            guard message.count == 37, message.prefix(4) == Self.finishMagic,
                  message[message.startIndex + 4] == role.peer.rawValue, let key = peerConfirmationKey else { throw Failure.invalidMessage }
            guard HMAC<SHA256>.isValidAuthenticationCode(message.suffix(32), authenticating: Self.context + message.prefix(5) + transcriptHash, using: key) else {
                throw Failure.authentication
            }
            peerConfirmationKey = nil
            state = .ready
            return nil
        case .ready:
            throw Failure.invalidState
        }
    }

    func seal(_ plaintext: Data) throws -> Data {
        guard isReady, let sendKey, plaintext.count <= Self.maximumPlaintext else { throw Failure.invalidState }
        guard sendSequence < UInt64.max else { throw Failure.exhausted }
        let sequence = Self.sequenceBytes(sendSequence)
        let header = Data([3]) + sequence
        let nonce = try AES.GCM.Nonce(data: Data(repeating: 0, count: 4) + sequence)
        let box = try AES.GCM.seal(plaintext, using: sendKey, nonce: nonce, authenticating: Self.context + transcriptHash + Data([role.rawValue]) + header)
        sendSequence += 1
        return header + box.ciphertext + box.tag
    }

    func open(_ record: Data) throws -> Data {
        guard isReady, let receiveKey else { throw Failure.invalidState }
        guard record.count >= 25, record.count <= Self.maximumRecord, record.first == 3,
              receiveSequence < UInt64.max, record.dropFirst().prefix(8) == Self.sequenceBytes(receiveSequence) else {
            throw Failure.invalidMessage
        }
        let nonce = try AES.GCM.Nonce(data: Data(repeating: 0, count: 4) + Self.sequenceBytes(receiveSequence))
        let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: record.dropFirst(9).dropLast(16), tag: record.suffix(16))
        let plaintext = try AES.GCM.open(box, using: receiveKey, authenticating: Self.context + transcriptHash + Data([role.peer.rawValue]) + record.prefix(9))
        receiveSequence += 1
        return plaintext
    }

    private static func sequenceBytes(_ value: UInt64) -> Data {
        Data((0..<8).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
    }
}
