import AVFoundation
import Foundation
import MediaPlayer

/// Main-thread only. The caller owns audio-session configuration and route safety.
/// Remote commands do not identify their physical source (AirPods, lock screen, etc.).
final class MediaButtons {
    var onSignal: () -> Void = {}
    var onPress: () -> Void = {}

    private enum Action { case play, pause, toggle, stop }
    private var handlers: [(MPRemoteCommand, Any, Bool)] = []
    private var player: AVAudioPlayer?
    private var routeObserver: NSObjectProtocol?
    private var enabled = false
    private var listening = false
    private var generation: UInt64 = 0
    private var lastPress = -Double.infinity
    private var acceptAfter = Double.infinity
    private let owner = UUID().uuidString

    init() {}

    func enable() {
        precondition(Thread.isMainThread)
        guard !enabled else { return }
        enabled = true
        listening = false
        generation &+= 1
        let token = generation
        // Discard queued commands around the initial route/session activation.
        acceptAfter = ProcessInfo.processInfo.systemUptime + 1
        lastPress = -Double.infinity
        let center = MPRemoteCommandCenter.shared()
        let commands: [(MPRemoteCommand, Action)] = [
            (center.playCommand, .play), (center.pauseCommand, .pause),
            (center.togglePlayPauseCommand, .toggle), (center.stopCommand, .stop)
        ]
        for (command, action) in commands {
            let wasEnabled = command.isEnabled
            let handler = command.addTarget { [weak self] _ in
                let receivedAt = ProcessInfo.processInfo.systemUptime
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.enabled, self.generation == token else { return }
                    self.onSignal()
                    self.receive(action, receivedAt: receivedAt)
                }
                return .success
            }
            handlers.append((command, handler, wasEnabled))
            command.isEnabled = true
        }
        #if os(iOS)
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self, self.enabled else { return }
            self.acceptAfter = ProcessInfo.processInfo.systemUptime + 1
        }
        #endif
        publish()
        playCue(from: 600, to: 600, duration: 0.09)
    }

    func setListening(_ live: Bool) {
        precondition(Thread.isMainThread)
        guard enabled, listening != live else { return }
        listening = live
        // A UI transition can also coincide with a remote transport event.
        lastPress = ProcessInfo.processInfo.systemUptime
        publish()
        playCue(from: live ? 650 : 900, to: live ? 900 : 500, duration: 0.14)
    }

    func disable() {
        precondition(Thread.isMainThread)
        guard enabled else { return }
        enabled = false
        listening = false
        generation &+= 1
        releaseResources()
    }

    private func receive(_ action: Action, receivedAt: TimeInterval) {
        let now = ProcessInfo.processInfo.systemUptime
        // Capture monotonic receipt time before hopping queues; do not assume that
        // the undocumented epoch of MPRemoteCommandEvent.timestamp is system uptime.
        guard receivedAt >= acceptAfter, now - receivedAt < 1,
              now - lastPress >= 0.45 else { return }
        switch action {
        case .stop:
            guard listening else { return }
        case .play, .pause, .toggle:
            break
        }
        lastPress = now
        onPress()
    }

    private func publish() {
        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = [
            MPMediaItemPropertyTitle: Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? ProcessInfo.processInfo.processName,
            MPMediaItemPropertyArtist: listening ? "Listening" : "Ready",
            MPNowPlayingInfoPropertyExternalContentIdentifier: owner,
            MPNowPlayingInfoPropertyIsLiveStream: true,
            // Remain logically playing while armed so a stem press sends pause.
            // No continuous (silent or otherwise) audio is played to retain ownership.
            MPNowPlayingInfoPropertyPlaybackRate: 1.0
        ]
        #if os(macOS)
        center.playbackState = .playing
        #endif
    }

    private func releaseResources() {
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
        routeObserver = nil
        for (command, handler, wasEnabled) in handlers {
            command.removeTarget(handler)
            command.isEnabled = wasEnabled
        }
        handlers.removeAll()
        player?.stop()
        player = nil
        let center = MPNowPlayingInfoCenter.default()
        if center.nowPlayingInfo?[MPNowPlayingInfoPropertyExternalContentIdentifier] as? String == owner {
            center.nowPlayingInfo = nil
            #if os(macOS)
            center.playbackState = .stopped
            #endif
        }
    }

    private func playCue(from start: Double, to end: Double, duration: Double) {
        player?.stop()
        player = try? AVAudioPlayer(data: Self.wave(from: start, to: end, duration: duration))
        player?.volume = 0.25
        player?.prepareToPlay()
        player?.play()
    }

    /// A short mono PCM WAV, generated in memory. Fade edges to avoid clicks.
    private static func wave(from start: Double, to end: Double, duration: Double) -> Data {
        let rate = 24_000
        let count = Int(Double(rate) * duration)
        var data = Data()
        func word<T: FixedWidthInteger>(_ value: T) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: "RIFF".utf8)
        word(UInt32(36 + count * 2))
        data.append(contentsOf: "WAVEfmt ".utf8)
        word(UInt32(16)); word(UInt16(1)); word(UInt16(1))
        word(UInt32(rate)); word(UInt32(rate * 2))
        word(UInt16(2)); word(UInt16(16))
        data.append(contentsOf: "data".utf8)
        word(UInt32(count * 2))
        var phase = 0.0
        for index in 0..<count {
            let t = Double(index) / Double(rate)
            let fade = max(0, min(1, min(t / 0.012, (duration - t) / 0.02)))
            let frequency = start + (end - start) * t / duration
            phase += 2 * Double.pi * frequency / Double(rate)
            word(Int16(sin(phase) * fade * 12_000))
        }
        return data
    }

    deinit {
        // Like the rest of this class, its owner must release it on the main thread.
        releaseResources()
    }
}
