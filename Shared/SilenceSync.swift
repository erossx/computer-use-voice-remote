import Foundation
import Combine
import CryptoKit

/// One record per installation. Only a picker action creates a dated revision.
/// The Mac relays the winning record unchanged, including across profile switches.
final class SilenceSync: ObservableObject {
    struct Choice: Codable, Equatable {
        let seconds: Int
        let micros: Int64
        let nonce: String

        func newer(than other: Choice) -> Bool {
            if micros != other.micros { return micros > other.micros }
            return nonce > other.nonce
        }
        var valid: Bool {
            [10,20,30].contains(seconds) && micros >= 0 &&
                (micros == 0 ? nonce.isEmpty : UUID(uuidString: nonce)?.uuidString == nonce)
        }
    }
    private static let key = "silenceChoice.v1"
    private let defaults: UserDefaults
    private let clock: () -> Int64
    private var choice: Choice
    @Published private(set) var seconds: Int
    var changed: (Int) -> Void = { _ in }
    private var links: [String: SettingsLink] = [:]

    init(defaults: UserDefaults = .standard,
         clock: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1_000_000) }) {
        self.defaults = defaults
        self.clock = clock
        let prior = defaults.integer(forKey: "silenceSeconds")
        if let raw = defaults.data(forKey: Self.key),
           let saved = try? JSONDecoder().decode(Choice.self, from: raw), saved.valid {
            choice = saved
        } else {
            choice = Choice(seconds: [10,20,30].contains(prior) ? prior : 20, micros: 0, nonce: "")
        }
        seconds = choice.seconds
        defaults.set(seconds, forKey: "silenceSeconds")
    }

    func select(_ value: Int) {
        guard [10,20,30].contains(value), value != seconds else { return }
        apply(Choice(seconds: value, micros: max(clock(), choice.micros + 1), nonce: UUID().uuidString))
    }

    private func apply(_ next: Choice) {
        choice = next
        defaults.set(encoded, forKey: Self.key)
        defaults.set(next.seconds, forKey: "silenceSeconds")
        if seconds != next.seconds {
            seconds = next.seconds
            changed(seconds)
        }
        for link in links.values where link.connected { link.wire.send(encoded) }
    }

    var encoded: Data { (try? JSONEncoder().encode(choice)) ?? Data() }

    func receive(_ packet: Data, fromMac: Bool) {
        guard packet.count <= 192,
              let candidate = try? JSONDecoder().decode(Choice.self, from: packet),
              candidate.valid, candidate.micros <= clock() + 300_000_000 else { return }
        // Only the initial, unversioned migration prefers the Mac's old preference.
        guard candidate.newer(than: choice) ||
                (fromMac && candidate.micros == 0 && choice.micros == 0 && candidate != choice) else {return}
        apply(candidate)
    }

    /// A separate key and endpoint for each approved peer. No voice or control
    /// command can be dispatched by a settings-only connection.
    func configure(_ name: String, key: String?, host: Bool, allowed: @escaping () -> Bool) {
        guard let key, UUID(uuidString: key) != nil else {
            links.removeValue(forKey: name)?.stop()
            return
        }
        let digest = HMAC<SHA256>.authenticationCode(for: Data("Airo/silence/v1".utf8),
                                                   using: SymmetricKey(data: Data(key.utf8)))
        let code = Data(digest).base64EncodedString()
        if links[name]?.code == code { return }
        links.removeValue(forKey: name)?.stop()
        let link = SettingsLink(code: code, host: host, allowed: allowed)
        links[name] = link
        link.snapshot = { [weak self] in self?.encoded }
        link.update = { [weak self] in self?.receive($0, fromMac: !host) }
        link.start()
    }

    func close() {
        for link in links.values { link.stop() }
        links.removeAll()
    }
    deinit { close() }
}

private final class SettingsLink {
    let wire = Wire()
    let code: String
    let host: Bool
    private let allowed: () -> Bool
    var snapshot: () -> Data? = { nil }
    var update: (Data) -> Void = { _ in }
    private(set) var connected = false
    private var timer: Timer?
    private var retry: DispatchWorkItem?
    private var last = 0.0
    private var failures = 0
    private var now: Double { ProcessInfo.processInfo.systemUptime }
    init(code: String, host: Bool, allowed: @escaping () -> Bool) {
        self.code = code
        #if WIRE_TEST
        wire.settingsTest = true
        #endif
        self.host = host
        self.allowed = allowed
        wire.onConnected = { [weak self] ok in
            guard let self else { return }
            connected = ok
            guard ok, allowed(), let data = snapshot() else { return }
            failures = 0
            last = now
            wire.send(data)
        }
        wire.onMessage = { [weak self] data in
            guard let self, connected, allowed() else { return }
            last = now
            if data != Data([0]) { update(data) }
        }
        wire.onFailure = { [weak self] in self?.reconnect() }
    }
    func start() {
        guard allowed() else {return}
        if host { wire.host(code: code, rotating: true) } else { wire.join(code: code) }
        if timer == nil {
            let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
                guard let self, connected, allowed() else {return}
                if now - last > 7 { wire.close(); reconnect() }
                else { wire.send(Data([0])) }
            }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }
    }
    private func reconnect() {
        retry?.cancel()
        failures = min(5, failures + 1)
        let job = DispatchWorkItem { [weak self] in self?.start() }
        retry = job
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(failures), execute: job)
    }
    func stop() {
        timer?.invalidate()
        timer = nil
        retry?.cancel()
        wire.close()
    }
}
