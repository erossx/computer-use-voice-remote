import AVFoundation
import Foundation

/// Permission must be granted before starting. Call start/stop on the main thread.
final class Mic {
    private var engine = AVAudioEngine()
    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var active = false
    private var pending = 0
    private var failureQueued = false
    private var tapped = false
    private var observers: [NSObjectProtocol] = []

    var headsetID:String?
    init() {}

    func start(deliver: @escaping (Data, Float) -> Void,
               failed: @escaping () -> Void) throws {
        precondition(Thread.isMainThread)
        stop()
        let session = AVAudioSession.sharedInstance()
        do {
            #if os(visionOS)
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.mixWithOthers])
            try session.setActive(true)
            guard session.currentRoute.inputs.first?.portType == .builtInMic else {
                throw NSError(domain:"Mic",code:1)
            }
            #else
            if let headsetID {
                try AVAudioApplication.shared.setInputMuted(false)
                guard let mic = session.currentRoute.inputs.first, mic.uid == headsetID, Headset.pods(mic) else {throw Headset.Failure.unavailable}
            } else {
                try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker])
                try? session.setPreferredSampleRate(48_000)
                try session.setActive(true)
                guard let microphone = session.availableInputs?.first(where: { $0.portType == .builtInMic }) else {
                    throw NSError(domain: "Mic", code: 1, userInfo: [NSLocalizedDescriptionKey: "Built-in microphone unavailable"])
                }
                try session.setPreferredInput(microphone)
                guard session.currentRoute.inputs.first?.uid == microphone.uid else {
                    throw NSError(domain: "Mic", code: 1)
                }
            }
            #endif
            #if os(iOS)
            // A fresh graph prevents voice processing from changing the AirPods recording route.
            engine = AVAudioEngine()
            #endif
            let input = engine.inputNode
            if headsetID == nil {
                if !input.isVoiceProcessingEnabled { try input.setVoiceProcessingEnabled(true) }
                input.isVoiceProcessingAGCEnabled = true
                input.voiceProcessingOtherAudioDuckingConfiguration = .init(
                    enableAdvancedDucking: false, duckingLevel: .min)
                guard session.currentRoute.inputs.first?.portType == .builtInMic else {
                    throw NSError(domain:"Mic",code:1)
                }
            }
            let expectedID = session.currentRoute.inputs.first?.uid
            let source = input.outputFormat(forBus: 0)
            let pendingLimit = 12
            let converter = try VoiceConverter(source: source)
            lock.lock()
            active = true
            let token = generation
            lock.unlock()
            let fail: () -> Void = { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let enqueue = self.active && self.generation == token && !self.failureQueued
                if enqueue { self.failureQueued = true }
                self.lock.unlock()
                guard enqueue else { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.isCurrent(token) else { return }
                    self.stop()
                    failed()
                }
            }
            observers.append(NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification,
                object: session, queue: .main) { note in
                    if (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) == AVAudioSession.InterruptionType.began.rawValue { fail() }
                })
            observers.append(NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification,
                object: session, queue: .main) { [weak self] _ in
                    guard let self, self.isCurrent(token) else { return }
                    // Any format change invalidates this converter; require an explicit restart.
                    let format = self.engine.inputNode.outputFormat(forBus: 0)
                    if session.currentRoute.inputs.first?.uid != expectedID ||
                        format.sampleRate != source.sampleRate || format.channelCount != source.channelCount { fail() }
                })
            observers.append(NotificationCenter.default.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification,
                object: session, queue: .main) { _ in fail() })
            input.installTap(onBus: 0, bufferSize: 1024, format: source) { [weak self] buffer, _ in
                guard let self, self.isCurrent(token) else { return }
                guard let output = converter.convert(buffer) else { fail(); return }
                guard let samples = output.int16ChannelData?[0] else { return }
                var offset = 0
                while offset < Int(output.frameLength) {
                    let count = min(2048, Int(output.frameLength) - offset)
                    self.lock.lock()
                    let accepted = self.active && self.generation == token && self.pending < pendingLimit
                    if accepted { self.pending += 1 }
                    self.lock.unlock()
                    guard accepted else { return }
                    let data = Data(bytes:samples.advanced(by:offset),count:count*2)
                    var energy: Float = 0
                    for index in offset..<(offset + count) {
                        let value = Float(samples[index]) / 32768
                        energy += value * value
                    }
                    let level = min(1, sqrt(energy / Float(count)))
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        self.lock.lock()
                        let current = self.active && self.generation == token
                        if self.generation == token { self.pending -= 1 }
                        self.lock.unlock()
                        if current { deliver(data, level) }
                    }
                    offset += count
                }
            }
            tapped = true
            engine.prepare()
            try engine.start()
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        precondition(Thread.isMainThread)
        lock.lock()
        active = false
        generation &+= 1
        pending = 0
        failureQueued = false
        lock.unlock()
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        engine.stop()
        if tapped { engine.inputNode.removeTap(onBus: 0); tapped = false }
        if headsetID == nil {try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)}
    }

    private func isCurrent(_ token: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return active && generation == token
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        engine.stop()
        if tapped { engine.inputNode.removeTap(onBus: 0) }
    }
}

/// Keep the converter alive across taps so fractional-rate inputs retain phase.
final class VoiceConverter {
    private let converter: AVAudioConverter
    private let target: AVAudioFormat

    init(source: AVAudioFormat) throws {
        guard source.sampleRate > 0, source.channelCount > 0,
              let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000,
                                         channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: source, to: target) else {
            throw NSError(domain: "Mic", code: 2, userInfo: [NSLocalizedDescriptionKey: "Unsupported microphone format"])
        }
        self.target = target
        self.converter = converter
        if source.sampleRate != target.sampleRate {
            converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
        }
    }

    func convert(_ input: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let capacity = AVAudioFrameCount(ceil(Double(input.frameLength) * target.sampleRate / input.format.sampleRate)) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return nil }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, state in
            if supplied { state.pointee = .noDataNow; return nil }
            supplied = true
            state.pointee = .haveData
            return input
        }
        return error == nil && status != .error ? output : nil
    }
}
