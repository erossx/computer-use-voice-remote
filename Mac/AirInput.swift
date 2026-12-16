import Foundation
import AudioToolbox
import CoreAudio
import Darwin

/// Input-only AUHAL pinned to one physical Bluetooth AirPods device.
final class AirInput {
    private var unit: AudioUnit?
    private var sink: Sink?
    private var muted = true
    private var mutex = pthread_mutex_t()
    private var storage: UnsafeMutablePointer<Float>?
    private var channels = 0
    private var maximumFrames = 0
    private var step = 1.0
    private var inputPosition = 0.0
    private var nextOutputPosition = 0.0
    private var previous: Float = 0
    private var firstSample = true

    init() { pthread_mutex_init(&mutex, nil) }
    deinit { stop(); pthread_mutex_destroy(&mutex) }

    // start and stop belong to the owning app's main thread.
    func start(device: AudioDeviceID, sink: Sink) throws {
        stop()
        let label = getName(device).lowercased()
        guard device != 0, label.contains("airpods") || label.contains("에어팟"),
              let transport = ids(device, kAudioDevicePropertyTransportType)?.first,
              [kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE].contains(transport),
              ids(device, kAudioDevicePropertyDeviceIsAlive) == [1],
              ids(device, kAudioDevicePropertyStreams, input)?.isEmpty == false else {
            throw Failure.message("The selected input is not a live physical AirPods microphone.")
        }
        var description = AudioComponentDescription(componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &description) else {
            throw Failure.message("AUHAL is unavailable.")
        }
        var candidate: AudioUnit?
        try check(AudioComponentInstanceNew(component, &candidate), "Create input AUHAL")
        guard let audio = candidate else { throw Failure.message("Input AUHAL was not created.") }
        var complete = false
        defer {
            if !complete {
                mute()
                AudioOutputUnitStop(audio)
                AudioUnitUninitialize(audio)
                AudioComponentInstanceDispose(audio)
                pthread_mutex_lock(&mutex)
                unit = nil
                self.sink = nil
                storage?.deallocate()
                storage = nil
                pthread_mutex_unlock(&mutex)
            }
        }
        var enabled: UInt32 = 1
        var disabled: UInt32 = 0
        try check(AudioUnitSetProperty(audio, kAudioOutputUnitProperty_EnableIO,
            kAudioUnitScope_Input, 1, &enabled, 4), "Enable microphone input")
        try check(AudioUnitSetProperty(audio, kAudioOutputUnitProperty_EnableIO,
            kAudioUnitScope_Output, 0, &disabled, 4), "Disable hardware output")
        var pinned = device
        try check(AudioUnitSetProperty(audio, kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global, 0, &pinned, 4), "Pin AirPods input")
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(AudioUnitGetProperty(audio, kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Input, 1, &format, &size), "Read AirPods input format")
        guard format.mSampleRate.isFinite, (8_000...192_000).contains(format.mSampleRate),
              (1...8).contains(format.mChannelsPerFrame) else {
            throw Failure.message("Unsupported AirPods microphone format.")
        }
        let channelCount = format.mChannelsPerFrame
        let rate = format.mSampleRate
        format = AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagsNativeFloatPacked,
            mBytesPerPacket: 4 * channelCount, mFramesPerPacket: 1,
            mBytesPerFrame: 4 * channelCount, mChannelsPerFrame: channelCount,
            mBitsPerChannel: 32, mReserved: 0)
        try check(AudioUnitSetProperty(audio, kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Output, 1, &format, size), "Set microphone float format")
        var callback = AURenderCallbackStruct(inputProc: { context, flags, time, _, frames, _ in
            Unmanaged<AirInput>.fromOpaque(context).takeUnretainedValue()
                .capture(flags: flags, time: time, frames: frames)
        }, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        try check(AudioUnitSetProperty(audio, kAudioOutputUnitProperty_SetInputCallback,
            kAudioUnitScope_Global, 0, &callback,
            UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "Set microphone callback")
        try check(AudioUnitInitialize(audio), "Initialize microphone")
        var bound: AudioDeviceID = 0
        size = 4
        try check(AudioUnitGetProperty(audio, kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global, 0, &bound, &size), "Verify pinned microphone")
        guard bound == device else { throw Failure.message("Microphone binding changed.") }
        var frames: UInt32 = 0
        size = 4
        try check(AudioUnitGetProperty(audio, kAudioUnitProperty_MaximumFramesPerSlice,
            kAudioUnitScope_Global, 0, &frames, &size), "Read microphone buffer limit")
        guard frames > 0, frames <= 65_536 else { throw Failure.message("Invalid microphone buffer limit.") }
        pthread_mutex_lock(&mutex)
        channels = Int(channelCount)
        maximumFrames = Int(frames)
        storage = .allocate(capacity: maximumFrames * channels)
        step = rate / 24_000
        inputPosition = 0
        nextOutputPosition = 0
        previous = 0
        firstSample = true
        unit = audio
        self.sink = sink
        muted = false
        pthread_mutex_unlock(&mutex)
        try check(AudioOutputUnitStart(audio), "Start AirPods microphone")
        complete = true
    }

    /// On return, any in-flight push has finished and all future pushes are gated.
    /// The owner can stop Sink as well to discard audio already queued there.
    func mute() {
        pthread_mutex_lock(&mutex)
        muted = true
        pthread_mutex_unlock(&mutex)
    }

    func stop() {
        mute()
        pthread_mutex_lock(&mutex)
        let audio = unit
        unit = nil
        sink = nil
        pthread_mutex_unlock(&mutex)
        if let audio {
            AudioOutputUnitStop(audio)
            AudioUnitUninitialize(audio)
            AudioComponentInstanceDispose(audio)
        }
        pthread_mutex_lock(&mutex)
        storage?.deallocate()
        storage = nil
        channels = 0
        maximumFrames = 0
        pthread_mutex_unlock(&mutex)
    }

    private func capture(flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                         time: UnsafePointer<AudioTimeStamp>, frames: UInt32) -> OSStatus {
        guard pthread_mutex_trylock(&mutex) == 0 else { return noErr }
        defer { pthread_mutex_unlock(&mutex) }
        guard !muted, let unit, let sink, let storage,
              frames > 0, Int(frames) <= maximumFrames else { return noErr }
        var buffers = AudioBufferList(mNumberBuffers: 1,
            mBuffers: AudioBuffer(mNumberChannels: UInt32(channels),
                mDataByteSize: frames * UInt32(channels) * 4, mData: storage))
        let status = AudioUnitRender(unit, flags, time, 1, frames, &buffers)
        guard status == noErr else {
            // An invalidated/disconnected input fails closed until stop/start.
            muted = true
            return status
        }
        var packet = Data()
        packet.reserveCapacity((Int(Double(frames) / step) + 2) * 2)
        for frame in 0..<Int(frames) {
            var mono: Float = 0
            for channel in 0..<channels { mono += storage[frame * channels + channel] }
            mono /= Float(channels)
            if !mono.isFinite { mono = 0 }
            mono = max(-1, min(1, mono))
            if firstSample { previous = mono; firstSample = false }
            while nextOutputPosition <= inputPosition {
                let fraction = Float(max(0, min(1, nextOutputPosition - (inputPosition - 1))))
                let sample = previous + (mono - previous) * fraction
                let pcm = Int16(max(-32_768, min(32_767, Int((sample * 32_768).rounded()))))
                let bits = UInt16(bitPattern: pcm)
                packet.append(UInt8(truncatingIfNeeded: bits))
                packet.append(UInt8(truncatingIfNeeded: bits >> 8))
                nextOutputPosition += step
            }
            previous = mono
            inputPosition += 1
        }
        // Keep positions small while retaining fractional phase across callbacks.
        nextOutputPosition -= inputPosition
        inputPosition = 0
        if !packet.isEmpty { sink.push(packet) }
        return noErr
    }

    private func check(_ status: OSStatus, _ operation: String) throws {
        if status != noErr { throw Failure.status(operation, status) }
    }
    private enum Failure: LocalizedError {
        case message(String)
        case status(String, OSStatus)
        var errorDescription: String? {
            switch self {
            case .message(let text): return NSLocalizedString(text,comment:"")
            case .status(let operation, let status): return "\(operation): \(status)"
            }
        }
    }
}
