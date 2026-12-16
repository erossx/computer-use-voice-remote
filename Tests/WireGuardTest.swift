// macOS: swiftc -D WIRE_TEST -swift-version 5 Shared/Wire.swift Tests/WireGuardTest.swift -o /tmp/VoiceRemoteWireGuardTest && /tmp/VoiceRemoteWireGuardTest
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
            scenarios = [.silentHandshake, .legacyRecord, .oversizedHello, .partialRecord, .concurrent].map { Scenario($0) }
            scenarios.forEach { $0.start() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 18) { fail("guard test timeout") }
        dispatchMain()
    }
    static func fail(_ reason: String) -> Never { print("FAIL: \(reason)"); exit(1) }
    static func success(_ kind: Scenario.Kind) {
        print("PASS: \(kind.rawValue)")
        passed += 1
        if passed == scenarios.count { exit(0) }
    }
}

final class Scenario {
    enum Kind: String { case silentHandshake, legacyRecord, oversizedHello, partialRecord, concurrent }
    let kind: Kind
    let host = Wire()
    let code = UUID().uuidString
    let validPeer = Wire()
    var raw: NWConnection?
    var channel: SecureChannel?
    var connected = false
    var completed = false
    var status = ""
    init(_ kind: Kind) { self.kind = kind }
    func start() {
        host.onState = { [weak self] message in
            guard let self else { return }
            self.status = message
            if self.raw == nil, let port = self.host.testPort { self.connect(port) }
        }
        host.onConnected = { [weak self] value in
            guard let self, value else { return }
            guard self.kind == .partialRecord || self.kind == .concurrent else { WireGuardTest.fail("unconfirmed peer connected: \(self.kind)") }
            self.connected = true
        }
        host.onMessage = { [weak self] data in
            guard let self, self.kind == .concurrent, self.connected,
                  self.host.verificationCode == self.validPeer.verificationCode,
                  !self.host.verificationCode.isEmpty, data == Data("verified".utf8)
            else { WireGuardTest.fail("unverified application payload delivered") }
            self.finish()
        }
        host.onFailure = { [weak self] in
            guard let self, !self.completed else { return }
            guard self.kind == .partialRecord, self.connected,
                  self.status.contains("데이터 수신 시간이 초과") else {
                WireGuardTest.fail("unexpected session failure for \(self.kind): \(self.status)")
            }
            self.verifyCleanup()
        }
        host.rejected = { [weak self] reason in
            guard let self, !self.completed else { return }
            let expected: String
            switch self.kind {
            case .silentHandshake: expected = "연결 시간이 초과"
            case .legacyRecord: expected = "보안 확인에 실패"
            case .oversizedHello: expected = "올바르지 않은 데이터"
            default: WireGuardTest.fail("unexpected rejection for \(self.kind): \(reason)")
            }
            guard self.host.testPort != nil, reason.contains(expected) else {
                WireGuardTest.fail("unexpected rejection or listener loss for \(self.kind): \(reason)")
            }
            self.verifyCleanup()
        }
        host.host(code: code)
    }
    func verifyCleanup() {
        guard host.pairingKey == nil, host.verificationCode.isEmpty else { WireGuardTest.fail("failed peer retains enrollment") }
        finish()
    }
    func finish() {
        guard !completed else {return}
        completed = true
        raw?.cancel()
        validPeer.close()
        host.close()
        WireGuardTest.success(kind)
    }
    func connect(_ port: NWEndpoint.Port) {
        let peer = NWConnection(host:"127.0.0.1",port:port,using:Wire.parameters(code:code))
        raw = peer
        peer.stateUpdateHandler = { [weak self] state in
            guard let self, case .ready = state else { return }
            switch self.kind {
            case .concurrent:
                Wire.testJoinPort = self.host.testPort
                self.validPeer.onConnected = { [weak self] ready in
                    if ready { self?.validPeer.send(Data("verified".utf8)) }
                }
                self.validPeer.join(code:self.code)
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
