import Foundation
import AudioToolbox
import CoreAudio
import Darwin

/// Plays 24 kHz, mono, signed little-endian PCM16 through virtual microphone only.
final class Sink {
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

    // 120 ms at 48 kHz. Overload drops oldest samples rather than building delay.
    private let capacity = 5_760
    private var samples = [Float](repeating: 0, count: 5_760)
    private var readIndex = 0
    private var count = 0
    private var previous: Float?
    private var lowByte: UInt8?
    private var accepting = false
    private var mutex = pthread_mutex_t()
    private let lifecycle = NSRecursiveLock()
    private var unit: AudioUnit?

    init() { pthread_mutex_init(&mutex, nil) }

    deinit {
        stop()
        pthread_mutex_destroy(&mutex)
    }

    func start(device: AudioDeviceID) throws {
        lifecycle.lock()
        defer { lifecycle.unlock() }
        stop()
        try Self.validate(device)

        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &description) else {
            throw Failure.message("AUHAL is unavailable.")
        }
        var created: AudioUnit?
        try Self.check(AudioComponentInstanceNew(component, &created), "Create AUHAL")
        guard let output = created else { throw Failure.message("AUHAL was not created.") }
        var complete = false
        defer {
            if !complete {
                AudioOutputUnitStop(output)
                AudioUnitUninitialize(output)
                AudioComponentInstanceDispose(output)
                clear()
            }
        }

        var disabled: UInt32 = 0
        var enabled: UInt32 = 1
        try Self.check(AudioUnitSetProperty(output, kAudioOutputUnitProperty_EnableIO,
            kAudioUnitScope_Input, 1, &disabled, 4), "Disable microphone input")
        try Self.check(AudioUnitSetProperty(output, kAudioOutputUnitProperty_EnableIO,
            kAudioUnitScope_Output, 0, &enabled, 4), "Enable output")
        var target = device
        try Self.check(AudioUnitSetProperty(output, kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global, 0, &target, UInt32(MemoryLayout.size(ofValue: target))),
            "Bind virtual microphone output")

        var format = AudioStreamBasicDescription(mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagsNativeFloatPacked,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8,
            mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        try Self.check(AudioUnitSetProperty(output, kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Input, 0, &format,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size)), "Set stereo 48 kHz format")
        var callback = AURenderCallbackStruct(inputProc: { context, flags, _, _, frames, data in
            guard let data else { return noErr }
            let sink = Unmanaged<Sink>.fromOpaque(context).takeUnretainedValue()
            return sink.render(frames: Int(frames), data: data, flags: flags)
        }, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        try Self.check(AudioUnitSetProperty(output, kAudioUnitProperty_SetRenderCallback,
            kAudioUnitScope_Input, 0, &callback,
            UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "Set output callback")
        try Self.check(AudioUnitInitialize(output), "Initialize AUHAL")
        var bound = AudioDeviceID(0)
        var boundSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        try Self.check(AudioUnitGetProperty(output, kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global, 0, &bound, &boundSize), "Verify bound output")
        guard bound == device else { throw Failure.message("virtual microphone output binding changed.") }
        try Self.validate(device)
        pthread_mutex_lock(&mutex)
        accepting = true
        pthread_mutex_unlock(&mutex)
        try Self.check(AudioOutputUnitStart(output), "Start virtual microphone output")
        unit = output
        complete = true
    }

    func push(_ data: Data) {
        pthread_mutex_lock(&mutex)
        defer { pthread_mutex_unlock(&mutex) }
        guard accepting else { return }
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            for byte in bytes {
                guard let low = lowByte else {
                    lowByte = byte
                    continue
                }
                lowByte = nil
                let value = Float(Int16(bitPattern: UInt16(low) | (UInt16(byte) << 8))) / 32_768
                // Linear interpolation, retaining phase across packet boundaries.
                append(((previous ?? value) + value) * 0.5)
                append(value)
                previous = value
            }
        }
    }

    func stop() {
        lifecycle.lock()
        defer { lifecycle.unlock() }
        clear()
        if let output = unit {
            unit = nil
            AudioOutputUnitStop(output)
            AudioUnitUninitialize(output)
            AudioComponentInstanceDispose(output)
        }
    }

    private func clear() {
        pthread_mutex_lock(&mutex)
        accepting = false
        // Release queued voice content as well as resetting its logical bounds.
        samples.withUnsafeMutableBytes { bytes in
            if let base = bytes.baseAddress { memset(base, 0, bytes.count) }
        }
        readIndex = 0
        count = 0
        previous = nil
        lowByte = nil
        pthread_mutex_unlock(&mutex)
    }

    // Caller owns mutex.
    private func append(_ value: Float) {
        if count == capacity {
            readIndex = (readIndex + 1) % capacity
            count -= 1
        }
        samples[(readIndex + count) % capacity] = value
        count += 1
    }

    private func render(frames: Int, data: UnsafeMutablePointer<AudioBufferList>,
                        flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>) -> OSStatus {
        let buffers = UnsafeMutableAudioBufferListPointer(data)
        for buffer in buffers {
            if let pointer = buffer.mData { memset(pointer, 0, Int(buffer.mDataByteSize)) }
        }
        flags.pointee.insert(.unitRenderAction_OutputIsSilence)
        // The real-time callback never waits for packet processing.
        guard pthread_mutex_trylock(&mutex) == 0 else { return noErr }
        defer { pthread_mutex_unlock(&mutex) }
        guard accepting, count > 0, buffers.count == 1,
              buffers[0].mNumberChannels == 2, let pointer = buffers[0].mData else { return noErr }
        let available = min(frames, Int(buffers[0].mDataByteSize) / 8, count)
        guard available > 0 else { return noErr }
        let destination = pointer.assumingMemoryBound(to: Float.self)
        for frame in 0..<available {
            let value = samples[readIndex]
            readIndex = (readIndex + 1) % capacity
            destination[frame * 2] = value
            destination[frame * 2 + 1] = value
        }
        count -= available
        flags.pointee.remove(.unitRenderAction_OutputIsSilence)
        return noErr
    }

    private static func check(_ status: OSStatus, _ operation: String) throws {
        if status != noErr { throw Failure.status(operation, status) }
    }

    private static func validate(_ device: AudioDeviceID) throws {
        guard device != kAudioObjectUnknown else { throw Failure.message("No virtual microphone device selected.") }
        guard VirtualMic.matches(device) else {
            throw Failure.message("지원하는 가상 마이크를 찾지 못했습니다.")
        }
        var address = property(kAudioDevicePropertyNominalSampleRate)
        var size: UInt32 = 0
        var rate: Float64 = 0
        size = UInt32(MemoryLayout<Float64>.size)
        try check(AudioObjectGetPropertyData(device, &address, 0, nil, &size, &rate), "Read output sample rate")
        guard rate == 48_000 else { throw Failure.message("오디오 MIDI 설정에서 가상 마이크의 포맷을 48,000Hz로 설정하세요.") }
        address.mSelector = kAudioDevicePropertyStreamConfiguration
        address.mScope = kAudioDevicePropertyScopeOutput
        try check(AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size), "Read output configuration size")
        guard Int(size) >= MemoryLayout<AudioBufferList>.size else {
            throw Failure.message("virtual microphone has no output configuration.")
        }
        let storage = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { storage.deallocate() }
        try check(AudioObjectGetPropertyData(device, &address, 0, nil, &size, storage), "Read output configuration")
        let list = storage.assumingMemoryBound(to: AudioBufferList.self)
        let channels = UnsafeMutableAudioBufferListPointer(list).reduce(0) { $0 + Int($1.mNumberChannels) }
        guard channels == 2 else { throw Failure.message("virtual microphone output must have two channels.") }
    }
}
