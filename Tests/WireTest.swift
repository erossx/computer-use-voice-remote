// Run on macOS: swiftc -swift-version 5 Shared/Wire.swift Tests/WireTest.swift -o /tmp/VoiceRemoteWireTest && /tmp/VoiceRemoteWireTest
import Foundation
import Network
import CryptoKit
import Security

@main
struct WireTest {
    static let host = Wire()
    static let client = Wire()
    static let code = UUID().uuidString
    static let messages = [Data(), Data([1, 2, 3]), Data(repeating: 0xa5, count: 16 * 1024)]
    static var received = 0
    static var hostPairing: String?
    static var hostComparison = ""
    static var clientPairing: String?
    static var clientComparison = ""
    static var connected = false
    static var disconnectExpected = false

    static func main() {
        setbuf(stdout, nil)
        DispatchQueue.main.async {
            host.onState = { print("host:", $0) }
            client.onState = { print("client:", $0) }
            host.onConnected = { value in
                if value {
                    guard let secret = host.pairingKey, UUID(uuidString: secret) != nil, host.verificationCode.count == 6 else {
                        finish(false, "host enrollment unavailable at confirmed connection")
                    }
                    hostPairing = secret
                    hostComparison = host.verificationCode
                }
            }
            host.onMessage = { data in
                dispatchPrecondition(condition: .onQueue(.main))
                host.send(data)
            }
            client.onMessage = { data in
                dispatchPrecondition(condition: .onQueue(.main))
                guard data == messages[received] else { finish(false, "message mismatch") }
                received += 1
                if received == messages.count {
                    guard hostPairing == clientPairing, hostComparison == clientComparison, clientPairing != code else {
                        finish(false, "session enrollment or comparison mismatch")
                    }
                    disconnectExpected = true
                    host.close()
                    guard host.pairingKey == nil, host.verificationCode.isEmpty else { finish(false, "close retained enrollment") }
                }
            }
            client.onConnected = { value in
                if value {
                    guard let secret = client.pairingKey, UUID(uuidString: secret) != nil, client.verificationCode.count == 6 else {
                        finish(false, "client enrollment unavailable at confirmed connection")
                    }
                    clientPairing = secret
                    clientComparison = client.verificationCode
                    connected = true
                    messages.forEach { client.send($0) }
                } else if connected && disconnectExpected {
                    client.closeWithoutCallbackForTest()
                    print("PASS: Bonjour TLS PSK + confirmed ephemeral AEAD, fresh shared enrollment, comparison code, empty/small/16KB frames, remote disconnect")
                    testWrongPSK()
                }
            }
            host.host(code: code)
            client.join(code: code)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 35) { finish(false, "timeout") }
        dispatchMain()
    }

    // Select the correct advertised service but deliberately use the wrong PSK.
    // This checks authentication independently of code-based Bonjour filtering.
    static var attacker: NWConnection?
    static var browser: NWBrowser?
    static func testWrongPSK() {
        connected = false
        host.onConnected = { if $0 { finish(false, "wrong PSK accepted by host") } }
        host.onState = { state in
            print("host authentication test:", state)
            if state.contains("코드가 다릅니다") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    finish(true, "host rejected wrong PSK before becoming connected")
                }
            }
        }
        host.host(code: code)
        let search = NWBrowser(for: .bonjour(type: "_vremic._tcp", domain: nil), using: .tcp)
        browser = search
        let expected = "VoiceRemote-" + SHA256.hash(data: Data(("discovery:" + code).utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        search.browseResultsChangedHandler = { results, _ in
            guard attacker == nil, let result = results.first(where: {
                if case let .service(name, _, _, _) = $0.endpoint { return name == expected }
                return false
            }) else { return }
            let tls = NWProtocolTLS.Options()
            let options = tls.securityProtocolOptions
            let badKey = Data(repeating: 7, count: 32)
            let identity = Data("VoiceRemote-v1".utf8)
            badKey.withUnsafeBytes { keyBytes in
                identity.withUnsafeBytes { identityBytes in
                    sec_protocol_options_add_pre_shared_key(options, DispatchData(bytes: keyBytes) as __DispatchData, DispatchData(bytes: identityBytes) as __DispatchData)
                }
            }
            sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
            sec_protocol_options_set_max_tls_protocol_version(options, .TLSv12)
            sec_protocol_options_append_tls_ciphersuite(options, tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!)
            let peer = NWConnection(to: result.endpoint, using: NWParameters(tls: tls))
            attacker = peer
            peer.stateUpdateHandler = { state in
                print("attacker:", state)
                switch state {
                case .ready: finish(false, "wrong PSK connected")
                case .failed(let error), .waiting(let error):
                    if case .tls = error { finish(true, "wrong PSK rejected with TLS error") }
                    finish(false, "unexpected network error: \(error)")
                default: break
                }
            }
            search.cancel()
            peer.start(queue: .main)
        }
        search.start(queue: .main)
    }

    static func finish(_ success: Bool, _ message: String) -> Never {
        print(success ? "PASS: \(message)" : "FAIL: \(message)")
        exit(success ? 0 : 1)
    }
}

private extension Wire {
    func closeWithoutCallbackForTest() { onConnected = { _ in }; close() }
}
