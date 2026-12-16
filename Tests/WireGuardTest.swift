// macOS: swiftc -swift-version 5 Shared/Wire.swift Tests/WireGuardTest.swift -o /tmp/VoiceRemoteWireGuardTest && /tmp/VoiceRemoteWireGuardTest
// Local synthetic peers and fresh disposable secrets only. No application is launched.
import Foundation
import Network
import CryptoKit
import Security

@main
struct WireGuardTest {
    static var scenarios: [Scenario] = []
    static var passed = 0
    static func main() {
        setbuf(stdout, nil)
        DispatchQueue.main.async {
            scenarios = [.silentHandshake, .legacyRecord, .oversizedHello, .partialRecord].map { Scenario($0) }
            scenarios.forEach { $0.start() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 18) { fail("guard test timeout") }
        dispatchMain()
    }
    static func fail(_ reason: String) -> Never { print("FAIL: \(reason)"); exit(1) }
    static func success(_ kind: Scenario.Kind) {
        print("PASS: \(kind.rawValue)")
        passed += 1
        if passed == 4 { exit(0) }
    }
}

final class Scenario {
    enum Kind: String { case silentHandshake, legacyRecord, oversizedHello, partialRecord }
    let kind: Kind
    let host = Wire()
    let code = UUID().uuidString
    var browser: NWBrowser?
    var raw: NWConnection?
    var channel: SecureChannel?
    var connected = false
    var completed = false
    var status = ""
    init(_ kind: Kind) { self.kind = kind }
    func start() {
        host.onState = { [weak self] in self?.status = $0 }
        host.onConnected = { [weak self] value in
            guard let self, value else { return }
            guard self.kind == .partialRecord else { WireGuardTest.fail("unconfirmed peer connected: \(self.kind)") }
            self.connected = true
        }
        host.onMessage = { _ in WireGuardTest.fail("unverified application payload delivered") }
        host.onFailure = { [weak self] in
            guard let self, !self.completed else { return }
            self.completed = true
            let expected: String
            switch self.kind {
            case .silentHandshake: expected = "연결 시간이 초과"
            case .partialRecord:
                guard self.connected else { WireGuardTest.fail("partial record did not reach confirmed session") }
                expected = "데이터 수신 시간이 초과"
            case .legacyRecord: expected = "보안 확인에 실패"
            case .oversizedHello: expected = "올바르지 않은 데이터"
            }
            guard self.status.contains(expected) else { WireGuardTest.fail("unexpected failure for \(self.kind): \(self.status)") }
            guard self.host.pairingKey == nil, self.host.verificationCode.isEmpty else { WireGuardTest.fail("failed peer retains enrollment") }
            self.browser?.cancel(); self.raw?.cancel()
            WireGuardTest.success(self.kind)
        }
        host.host(code: code)
        let serviceName = "VoiceRemote-" + SHA256.hash(data: Data(("discovery:" + code).utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        let search = NWBrowser(for: .bonjour(type: "_vremic._tcp", domain: nil), using: .tcp)
        browser = search
        search.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self, self.raw == nil, let result = results.first(where: {
                if case let .service(name, _, _, _) = $0.endpoint { return name == serviceName }; return false
            }) else { return }
            self.connect(result.endpoint)
            search.cancel()
        }
        search.start(queue: .main)
    }
    func connect(_ endpoint: NWEndpoint) {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        let key = Data(SHA256.hash(data: Data(("VoiceRemote TLS PSK v1:" + code).utf8)))
        let identity = Data("VoiceRemote-v1".utf8)
        key.withUnsafeBytes { keyBytes in identity.withUnsafeBytes { identityBytes in
            sec_protocol_options_add_pre_shared_key(options, DispatchData(bytes: keyBytes) as __DispatchData, DispatchData(bytes: identityBytes) as __DispatchData)
        } }
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_append_tls_ciphersuite(options, tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!)
        let peer = NWConnection(to: endpoint, using: NWParameters(tls: tls))
        raw = peer
        peer.stateUpdateHandler = { [weak self] state in
            guard let self, case .ready = state else { return }
            switch self.kind {
            case .silentHandshake: break
            case .legacyRecord: self.send(Data([0, 0, 0, 3, 1, 2, 3]))
            case .oversizedHello: self.send(Data([0, 0, 0, 102]))
            case .partialRecord:
                self.channel = SecureChannel(role: .join, code: self.code)
                self.sendFrame(self.channel!.hello)
                self.readHandshake()
            }
        }
        peer.start(queue: .main)
    }
    func send(_ data: Data) { raw!.send(content: data, completion: .contentProcessed { error in
        if let error { WireGuardTest.fail("synthetic peer send failed: \(error)") }
    }) }
    func sendFrame(_ data: Data) { send(Data([0, 0, 0, UInt8(data.count)]) + data) }
    func readHandshake() {
        raw!.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] data, _, _, error in
            guard let self, error == nil, let data, data.count == 4 else { WireGuardTest.fail("synthetic peer header failed") }
            let length = data.reduce(0) { ($0 << 8) | Int($1) }
            guard length > 0, length <= 101 else { WireGuardTest.fail("synthetic peer header length") }
            self.raw!.receive(minimumIncompleteLength: length, maximumLength: length) { payload, _, _, error in
                guard error == nil, let payload, payload.count == length else { WireGuardTest.fail("synthetic handshake read failed") }
                do {
                    if let response = try self.channel!.receiveHandshake(payload) { self.sendFrame(response) }
                    if self.channel!.isReady { self.send(Data([0])) }
                    else { self.readHandshake() }
                } catch { WireGuardTest.fail("synthetic handshake failed: \(error)") }
            }
        }
    }
}
