// macOS: swiftc -swift-version 5 Shared/Wire.swift Tests/SecureChannelTest.swift -o /tmp/VoiceRemoteSecureChannelTest && /tmp/VoiceRemoteSecureChannelTest
// Every key in this test is freshly generated; no application credentials are read.
import Foundation
import CryptoKit

@main
struct SecureChannelTest {
    static func require(_ condition: @autoclosure () -> Bool, _ label: String) {
        guard condition() else { fatalError("FAIL: \(label)") }
    }
    static func rejects(_ label: String, _ body: () throws -> Void) {
        do { try body(); fatalError("FAIL: accepted \(label)") } catch {}
    }
    static func complete(code: String) throws -> (SecureChannel, SecureChannel) {
        let host = SecureChannel(role: .host, code: code)
        let join = SecureChannel(role: .join, code: code)
        require(host.pairingKey == nil && join.pairingKey == nil && host.verificationCode.isEmpty, "enrollment before handshake")
        rejects("premature application data") { _ = try host.seal(Data()) }
        let hostFinish = try host.receiveHandshake(join.hello)!
        let joinFinish = try join.receiveHandshake(host.hello)!
        require(!host.isReady && !join.isReady && host.pairingKey == nil && join.verificationCode.isEmpty, "ready before confirmation")
        rejects("reflected host confirmation") { _ = try host.receiveHandshake(hostFinish) }
        _ = try host.receiveHandshake(joinFinish)
        _ = try join.receiveHandshake(hostFinish)
        require(host.isReady && join.isReady, "mutual confirmation")
        require(host.pairingKey == join.pairingKey && host.pairingKey != code, "fresh shared enrollment")
        require(UUID(uuidString: host.pairingKey!) != nil, "UUID enrollment encoding")
        require(host.verificationCode == join.verificationCode && host.verificationCode.count == 6, "shared comparison")
        rejects("duplicate handshake") { _ = try host.receiveHandshake(joinFinish) }
        return (host, join)
    }
    static func main() throws {
        let code = UUID().uuidString
        let (host, join) = try complete(code: code)
        let (secondHost, secondJoin) = try complete(code: code)
        require(host.pairingKey != secondHost.pairingKey, "distinct enrollment each session")
        for plaintext in [Data(), Data([1, 2, 3]), Data(repeating: 0xa5, count: SecureChannel.maximumPlaintext)] {
            let record = try host.seal(plaintext)
            require(record.count == plaintext.count + 25, "record overhead")
            require(tryOpen(join, record) == plaintext, "host to join")
            let reply = try join.seal(plaintext)
            require(tryOpen(host, reply) == plaintext, "join to host")
            rejects("replay") { _ = try join.open(record) }
        }
        rejects("oversized plaintext") { _ = try host.seal(Data(repeating: 0, count: SecureChannel.maximumPlaintext + 1)) }
        rejects("oversized record") { _ = try join.open(Data(repeating: 0, count: SecureChannel.maximumRecord + 1)) }
        rejects("empty unencrypted record") { _ = try join.open(Data()) }
        let next = try host.seal(Data("test-only payload".utf8))
        let later = try host.seal(Data("next test payload".utf8))
        rejects("out-of-order record") { _ = try join.open(later) }
        for offset in [0, 8, 9, next.count - 1] {
            var corrupt = next
            corrupt[offset] ^= 1
            rejects("tampered record byte \(offset)") { _ = try join.open(corrupt) }
        }
        rejects("direction reflection") { _ = try host.open(next) }
        require(tryOpen(join, next) == Data("test-only payload".utf8), "valid record after rejected corruption")
        require(tryOpen(join, later) == Data("next test payload".utf8), "ordered recovery in isolated parser")
        let otherRecord = try secondHost.seal(Data([7]))
        let (_, thirdJoin) = try complete(code: code)
        rejects("cross-session record") { _ = try thirdJoin.open(otherRecord) }
        require(tryOpen(secondJoin, otherRecord) == Data([7]), "other session retained")

        let unauthenticated = SecureChannel(role: .host, code: code)
        let wrongSecret = SecureChannel(role: .join, code: UUID().uuidString)
        rejects("wrong PSK hello") { _ = try unauthenticated.receiveHandshake(wrongSecret.hello) }
        let validPeer = SecureChannel(role: .join, code: code)
        rejects("same-role/reflected hello") { _ = try unauthenticated.receiveHandshake(unauthenticated.hello) }
        for offset in [0, 4, 5, 36, 68, 100] {
            var corrupt = validPeer.hello
            corrupt[offset] ^= 1
            rejects("tampered hello byte \(offset)") { _ = try unauthenticated.receiveHandshake(corrupt) }
        }
        rejects("legacy plaintext") { _ = try unauthenticated.receiveHandshake(Data("legacy remote input".utf8)) }
        rejects("truncated hello") { _ = try unauthenticated.receiveHandshake(Data(validPeer.hello.dropLast())) }
        rejects("extended hello") { _ = try unauthenticated.receiveHandshake(validPeer.hello + Data([0])) }
        // A PSK holder's all-zero X25519 point must not yield a usable session.
        var invalidPoint = validPeer.hello
        invalidPoint.replaceSubrange(5..<37, with: Data(repeating: 0, count: 32))
        let authKey = SymmetricKey(data: SHA256.hash(data: Data(("VoiceRemote handshake PSK v2:" + code).utf8)))
        let invalidMAC = HMAC<SHA256>.authenticationCode(for: Data("VoiceRemote secure channel v2".utf8) + invalidPoint.prefix(69), using: authKey)
        invalidPoint.replaceSubrange(69..<101, with: Data(invalidMAC))
        rejects("low-order X25519 point") { _ = try unauthenticated.receiveHandshake(invalidPoint) }

        let firstHost = SecureChannel(role: .host, code: code)
        let firstJoin = SecureChannel(role: .join, code: code)
        let unrelatedHost = SecureChannel(role: .host, code: code)
        _ = try firstHost.receiveHandshake(firstJoin.hello)
        let unrelatedFinish = try firstJoin.receiveHandshake(unrelatedHost.hello)!
        rejects("cross-transcript confirmation") { _ = try firstHost.receiveHandshake(unrelatedFinish) }
        require(!firstHost.isReady && firstHost.pairingKey == nil, "failed confirmation exposes no enrollment")
        print("PASS: PSK authentication, role/transcript binding, explicit confirmation, fresh enrollment, directional AEAD, tamper/replay/order/size/legacy rejection, low-order X25519 rejection")
    }
    static func tryOpen(_ channel: SecureChannel, _ record: Data) -> Data {
        do { return try channel.open(record) } catch { fatalError("unexpected open failure: \(error)") }
    }
}
