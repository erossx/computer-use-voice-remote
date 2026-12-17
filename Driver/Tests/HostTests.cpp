#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CFPlugInCOM.h>
#include <mach/mach_time.h>
#include <algorithm>
#include <atomic>
#include <cassert>
#include <cmath>
#include <cstdio>
#include <limits>
#include <thread>
#include <vector>
#include "../Loopback.hpp"

namespace {
constexpr AudioObjectID device = 2, input = 3, output = 4;
AudioServerPlugInDriverRef driver;
std::atomic<unsigned> notifications{0};
OSStatus changed(AudioServerPlugInHostRef, AudioObjectID, UInt32, const AudioObjectPropertyAddress *) {
    ++notifications;
    return noErr;
}
OSStatus copyStorage(AudioServerPlugInHostRef, CFStringRef, CFPropertyListRef *data) {
    *data = nullptr;
    return noErr;
}
OSStatus writeStorage(AudioServerPlugInHostRef, CFStringRef, CFPropertyListRef) { return noErr; }
OSStatus deleteStorage(AudioServerPlugInHostRef, CFStringRef) { return noErr; }
OSStatus requestChange(AudioServerPlugInHostRef, AudioObjectID, UInt64, void *) {
    assert(false && "The fixed format should not request configuration changes");
    return noErr;
}
AudioServerPlugInHostInterface host{changed, copyStorage, writeStorage, deleteStorage, requestChange};

AudioObjectPropertyAddress address(AudioObjectPropertySelector selector,
                                  AudioObjectPropertyScope scope = kAudioObjectPropertyScopeGlobal) {
    return {selector, scope, kAudioObjectPropertyElementMain};
}
template<typename T> T get(AudioObjectID object, AudioObjectPropertySelector selector,
                           AudioObjectPropertyScope scope = kAudioObjectPropertyScopeGlobal) {
    T value{};
    auto a = address(selector, scope);
    UInt32 size = 0;
    assert((*driver)->HasProperty(driver, object, 0, &a));
    assert((*driver)->GetPropertyDataSize(driver, object, 0, &a, 0, nullptr, &size) == noErr);
    assert(size == sizeof(value));
    assert((*driver)->GetPropertyData(driver, object, 0, &a, 0, nullptr,
                                      sizeof(value), &size, &value) == noErr);
    assert(size == sizeof(value));
    return value;
}
template<typename T> OSStatus set(AudioObjectID object, AudioObjectPropertySelector selector, T value) {
    auto a = address(selector);
    return (*driver)->SetPropertyData(driver, object, 0, &a, 0, nullptr, sizeof(value), &value);
}
OSStatus io(bool reading, double time, std::vector<float> &data, bool validTime = true, UInt32 client = 10) {
    AudioServerPlugInIOCycleInfo cycle{};
    cycle.mOutputTime.mSampleTime = time;
    cycle.mInputTime.mSampleTime = time >= 0 ? time + skydive::Loopback::inputDelay : time;
    cycle.mInputTime.mFlags = cycle.mOutputTime.mFlags = validTime ? kAudioTimeStampSampleTimeValid : 0;
    return (*driver)->DoIOOperation(driver, device, reading ? input : output, client,
        reading ? kAudioServerPlugInIOOperationReadInput : kAudioServerPlugInIOOperationWriteMix,
        UInt32(data.size() / 2), &cycle, data.data(), nullptr);
}
void silence(const std::vector<float> &data) {
    assert(std::all_of(data.begin(), data.end(), [](float x) { return x == 0; }));
}
void properties() {
    assert(get<UInt32>(device, kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioObjectPropertyScopeInput) == 1);
    assert(get<UInt32>(device, kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioObjectPropertyScopeOutput) == 0);
    assert(get<UInt32>(device, kAudioDevicePropertyDeviceCanBeDefaultSystemDevice, kAudioObjectPropertyScopeOutput) == 0);
    assert(get<Float64>(device, kAudioDevicePropertyNominalSampleRate) == 48000);
    assert(get<UInt32>(device, kAudioDevicePropertyZeroTimeStampPeriod) >= 10923);
    assert(get<UInt32>(input, kAudioStreamPropertyDirection) == 1);
    assert(get<UInt32>(output, kAudioStreamPropertyDirection) == 0);
    assert(get<UInt32>(input, kAudioStreamPropertyLatency) == 0);
    assert(get<UInt32>(device, kAudioDevicePropertyLatency, kAudioObjectPropertyScopeInput) == skydive::Loopback::inputDelay);
    assert(get<UInt32>(device, kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput) == 0);
    assert(get<AudioObjectID>(device, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput) == input);
    assert(get<AudioObjectID>(device, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput) == output);
    auto name = get<CFStringRef>(device, kAudioObjectPropertyName);
    assert(CFEqual(name, CFSTR("Airo Mic")));
    CFRelease(name);
    auto uid = get<CFStringRef>(device, kAudioDevicePropertyDeviceUID);
    assert(CFEqual(uid, CFSTR("com.leeslab.skydiveRemote.mic")));
    auto translate = address(kAudioPlugInPropertyTranslateUIDToDevice);
    UInt32 size = 0;
    AudioObjectID translated = 0;
    assert((*driver)->GetPropertyData(driver, kAudioObjectPlugInObject, 0, &translate,
        sizeof(uid), &uid, sizeof(translated), &size, &translated) == noErr && translated == device);
    CFRelease(uid);
    uid = CFSTR("unrelated.device");
    assert((*driver)->GetPropertyData(driver, kAudioObjectPlugInObject, 0, &translate,
        sizeof(uid), &uid, sizeof(translated), &size, &translated) == noErr && translated == 0);
    assert((*driver)->GetPropertyData(driver, kAudioObjectPlugInObject, 0, &translate,
        0, nullptr, sizeof(translated), &size, &translated) == kAudioHardwareBadPropertySizeError);

    const auto f = get<AudioStreamBasicDescription>(input, kAudioStreamPropertyPhysicalFormat);
    assert(f.mSampleRate == 48000 && f.mChannelsPerFrame == 2 && f.mBytesPerFrame == 8 &&
           f.mFormatFlags == kAudioFormatFlagsNativeFloatPacked && f.mBitsPerChannel == 32);
    assert(set(input, kAudioStreamPropertyVirtualFormat, f) == noErr);
    auto badFormat = f;
    badFormat.mFormatFlags |= kAudioFormatFlagIsNonInterleaved;
    assert(set(input, kAudioStreamPropertyVirtualFormat, badFormat) == kAudioDeviceUnsupportedFormatError);
    assert(set(device, kAudioDevicePropertyNominalSampleRate, Float64(44100)) != noErr);
    assert(set(device, kAudioDevicePropertyNominalSampleRate, Float64(48000)) == noErr);
    assert(set(device, kAudioDevicePropertyDeviceIsAlive, UInt32(0)) != noErr);

    auto a = address(kAudioDevicePropertyStreams);
    struct { AudioObjectID first; UInt32 canary; } truncated{0, 0xabcdef01};
    assert((*driver)->GetPropertyData(driver, device, 0, &a, 0, nullptr, 4, &size, &truncated) == noErr);
    assert(size == 4 && truncated.first == input && truncated.canary == 0xabcdef01);
    a = address(kAudioDevicePropertyNominalSampleRate);
    assert((*driver)->GetPropertyData(driver, device, 0, &a, 0, nullptr, 4, &size, &truncated)
        == kAudioHardwareBadPropertySizeError);
    assert(truncated.canary == 0xabcdef01);
    assert(!(*driver)->HasProperty(driver, 999, 0, &a));
    a.mScope = kAudioObjectPropertyScopePlayThrough;
    assert(!(*driver)->HasProperty(driver, device, 0, &a));
    a = address(kAudioObjectPropertyOwnedObjects);
    AudioClassID wanted = kAudioDeviceClassID;
    assert((*driver)->GetPropertyDataSize(driver, device, 0, &a, sizeof(wanted), &wanted, &size) == noErr);
    assert(size == 0);
    wanted = kAudioStreamClassID;
    assert((*driver)->GetPropertyDataSize(driver, device, 0, &a, sizeof(wanted), &wanted, &size) == noErr);
    assert(size == 8);
}

void admission() {
    AudioServerPlugInClientInfo stranger{40, 1000, true, CFSTR("com.example.recorder")};
    AudioServerPlugInClientInfo missing{41, 1000, true, nullptr};
    AudioServerPlugInClientInfo invalidPID{42, 0, true, CFSTR("com.openai.sky.dive")};
    for (const auto &client : {stranger, missing, invalidPID}) {
        assert((*driver)->AddDeviceClient(driver, device, &client) == noErr);
        assert((*driver)->StartIO(driver, device, client.mClientID) != noErr);
        assert((*driver)->RemoveDeviceClient(driver, device, &client) == noErr);
    }
    assert((*driver)->StartIO(driver, device, 999) != noErr); // unknown identity
    assert((*driver)->StartIO(driver, device, kAudioServerPlugInHostClientID) == noErr);
    assert((*driver)->StopIO(driver, device, kAudioServerPlugInHostClientID) == noErr);
    UInt32 clientID = 10;
    for (const auto bundle : {CFSTR("com.leeslab.voiceRemote.bridge"),
                             CFSTR("com.openai.sky.dive"), CFSTR("com.apple.replayd")}) {
        AudioServerPlugInClientInfo client{clientID, 1000, true, bundle};
        assert((*driver)->AddDeviceClient(driver, device, &client) == noErr);
        assert((*driver)->StartIO(driver, device, clientID) == noErr);
        auto replacement = client;
        replacement.mBundleID = CFSTR("com.example.recorder");
        assert((*driver)->AddDeviceClient(driver, device, &replacement) != noErr);
        assert((*driver)->RemoveDeviceClient(driver, device, &client) == noErr);
        assert(get<UInt32>(device, kAudioDevicePropertyDeviceIsRunning) == 0);
        assert((*driver)->StartIO(driver, device, clientID) != noErr);
        assert((*driver)->AddDeviceClient(driver, device, &client) == noErr);
        clientID += 10; // leave the three identities registered for lifecycle tests
    }
}
void audioAndLifecycle() {
    std::vector<float> source(256 * 2), received(source.size(), 9), second(source.size(), 9);
    for (size_t i = 0; i < source.size(); ++i) source[i] = float(i + 1) / 1024;
    assert(io(true, 0, received) == noErr);
    silence(received);
    assert((*driver)->StartIO(driver, device, 10) == noErr);
    assert((*driver)->StartIO(driver, device, 10) == noErr); // duplicate start is idempotent
    assert((*driver)->StartIO(driver, device, 20) == noErr);
    assert(get<UInt32>(device, kAudioDevicePropertyDeviceIsRunning) == 1);
    Boolean will = false, inPlace = false;
    assert((*driver)->WillDoIOOperation(driver, device, 10, kAudioServerPlugInIOOperationWriteMix,
                                        &will, &inPlace) == noErr && will && inPlace);
    assert((*driver)->WillDoIOOperation(driver, device, 10, kAudioServerPlugInIOOperationReadInput,
                                        &will, &inPlace) == noErr && will && inPlace);
    assert(io(false, 1000, source) == noErr);
    AudioServerPlugInIOCycleInfo early{};
    early.mInputTime.mSampleTime = 1000;
    early.mInputTime.mFlags = kAudioTimeStampSampleTimeValid;
    assert((*driver)->DoIOOperation(driver, device, input, 20, kAudioServerPlugInIOOperationReadInput,
            256, &early, received.data(), nullptr) == noErr);
    silence(received);
    assert(io(true, 1000, received) == noErr && received == source);
    assert(io(true, 1000, second, true, 20) == noErr && second == source); // independent reader
    assert(io(true, 1256, received) == noErr);
    silence(received); // no repeats when the producer stops sending
    assert(io(true, 1000 + skydive::Loopback::capacity, received) == noErr);
    silence(received); // same ring index, different timeline

    std::vector<float> partial(512 * 2, 9);
    assert(io(true, 872, partial) == noErr);
    for (size_t frame = 0; frame < 512; ++frame) {
        const bool written = frame >= 128 && frame < 384;
        for (size_t channel = 0; channel < 2; ++channel)
            assert(partial[frame * 2 + channel] == (written ? source[(frame - 128) * 2 + channel] : 0));
    }
    assert(io(false, skydive::Loopback::capacity - 128, source) == noErr);
    assert(io(true, skydive::Loopback::capacity - 128, received) == noErr && received == source);
    assert(io(false, 1000 + skydive::Loopback::capacity, source) == noErr);
    assert(io(true, 1000, received) == noErr);
    silence(received); // overwritten old timestamp is never replayed

    assert(set(output, kAudioStreamPropertyIsActive, UInt32(0)) == noErr);
    assert(set(output, kAudioStreamPropertyIsActive, UInt32(1)) == noErr);
    assert(notifications == 2);
    assert(io(true, 1000 + skydive::Loopback::capacity, received) == noErr);
    silence(received); // stream activation invalidates previously published data
    for (double invalid : {-1.0, 0.5, std::numeric_limits<double>::infinity(),
                           std::numeric_limits<double>::quiet_NaN(), 0x1p54}) {
        std::fill(received.begin(), received.end(), 9);
        assert(io(true, invalid, received) == noErr);
        silence(received);
    }
    assert(io(true, 1000, received, false) == noErr);
    silence(received);

    Float64 sample1, sample2;
    UInt64 host1, host2, seed1, seed2;
    assert((*driver)->GetZeroTimeStamp(driver, device, 10, &sample1, &host1, &seed1) == noErr);
    assert((*driver)->GetZeroTimeStamp(driver, device, 10, &sample2, &host2, &seed2) == noErr);
    assert(sample2 >= sample1 && host2 >= host1 && host2 <= mach_absolute_time() && seed1 == seed2);
    assert(std::fmod(sample2, get<UInt32>(device, kAudioDevicePropertyZeroTimeStampPeriod)) == 0);

    assert((*driver)->StopIO(driver, device, 10) == noErr);
    assert(get<UInt32>(device, kAudioDevicePropertyDeviceIsRunning) == 1);
    assert((*driver)->StopIO(driver, device, 10) != noErr); // no count underflow
    assert(io(false, 1000, source) == noErr); // stopped client's write is discarded
    assert(io(true, 1000, received, true, 20) == noErr);
    silence(received);
    assert(io(false, 1000, source, true, 20) == noErr);
    for (UInt32 inactive : {10u, 30u, 999u}) {
        received = source;
        assert(io(true, 1000, received, true, inactive) == noErr);
        silence(received);
    }
    assert(io(true, 1000, received, true, 20) == noErr && received == source);
    assert((*driver)->StopIO(driver, device, 20) == noErr);
    assert(get<UInt32>(device, kAudioDevicePropertyDeviceIsRunning) == 0);
    assert((*driver)->StartIO(driver, device, 30) == noErr);
    assert(io(true, 1000, received, true, 30) == noErr);
    silence(received); // restart excludes the previous session
    assert((*driver)->StopIO(driver, device, 30) == noErr);
    std::vector<float> oversized((skydive::Loopback::maximumFrames + 1) * 2, 9);
    assert(io(false, 0, oversized) == kAudioHardwareIllegalOperationError);
    AudioServerPlugInIOCycleInfo cycle{};
    assert((*driver)->DoIOOperation(driver, device, input, 10, kAudioServerPlugInIOOperationWriteMix,
                                    0, &cycle, nullptr, nullptr) != noErr);
}

void clientBoundaryPrivacy() {
    std::vector<float> source(128, 0.25f), received(128, 9);
    const auto shared = kAudioServerPlugInHostClientID;
    assert((*driver)->StartIO(driver, device, shared) == noErr);
    assert(io(false, 2000, source, true, shared) == noErr);
    assert(io(true, 2000, received, true, shared) == noErr && received == source);
    assert((*driver)->StartIO(driver, device, 10) == noErr);
    assert(io(true, 2000, received, true, shared) == noErr);
    silence(received); // joining while host remains running excludes earlier audio
    assert(io(false, 2000, source, true, shared) == noErr);
    assert((*driver)->StartIO(driver, device, 10) == noErr);
    assert(io(true, 2000, received, true, shared) == noErr && received == source);
    assert((*driver)->StopIO(driver, device, 10) == noErr);
    assert(io(true, 2000, received, true, shared) == noErr);
    silence(received); // partial stop invalidates even with the shared host active
    assert((*driver)->StartIO(driver, device, 20) == noErr);
    assert(io(false, 2000, source, true, shared) == noErr);
    AudioServerPlugInClientInfo reader{20, 1000, true, CFSTR("com.openai.sky.dive")};
    assert((*driver)->RemoveDeviceClient(driver, device, &reader) == noErr);
    assert(io(true, 2000, received, true, shared) == noErr);
    silence(received); // removal without a matching stop also clears old audio
    assert(get<UInt32>(device, kAudioDevicePropertyDeviceIsRunning) == 1);
    assert(io(false, 2100, source, true, shared) == noErr);
    assert(io(true, 2100, received, true, shared) == noErr && received == source);
    assert((*driver)->StopIO(driver, device, shared) == noErr);
}

void concurrentRing() {
    // Force repeated wraparound with concurrent readers and stream invalidations.
    auto ring = new skydive::Loopback;
    std::atomic<bool> done{false};
    std::atomic<uint64_t> latest{0};
    auto reader = [&] {
        float samples[64 * 2];
        do {
            const uint64_t first = latest.load();
            ring->read(first, 64, samples, ring->epoch());
            for (unsigned i = 0; i < 64; ++i) {
                const float expected = float(first + i + 1);
                // Each stereo pair must be a coherent published sample or silence.
                assert((samples[2*i] == expected && samples[2*i+1] == -expected) ||
                       (samples[2*i] == 0 && samples[2*i+1] == 0));
            }
        } while (!done.load());
    };
    std::thread reader1(reader), reader2(reader);
    for (uint64_t first = 0; first < 1000000; first += 64) {
        float samples[64 * 2];
        for (unsigned i = 0; i < 64; ++i) {
            samples[2*i] = float(first + i + 1);
            samples[2*i+1] = -samples[2*i];
        }
        assert(ring->write(first, 64, samples, ring->epoch()));
        latest.store(first);
        if (first % 4096 == 0) ring->invalidate();
    }
    done.store(true);
    reader1.join();
    reader2.join();
    delete ring;
}
} // namespace

int main(int argc, char **argv) {
    assert(argc == 2);
    const auto url = CFURLCreateFromFileSystemRepresentation(nullptr,
        reinterpret_cast<const UInt8 *>(argv[1]), std::strlen(argv[1]), true);
    assert(url);
    CFBundleRef bundle = CFBundleCreate(nullptr, url);
    CFRelease(url);
    assert(bundle && CFBundleLoadExecutable(bundle));
    using Factory = void *(*)(CFAllocatorRef, CFUUIDRef);
    auto factory = reinterpret_cast<Factory>(CFBundleGetFunctionPointerForName(bundle, CFSTR("SkydiveFactory")));
    assert(factory && factory(nullptr, IUnknownUUID) == nullptr);
    driver = static_cast<AudioServerPlugInDriverRef>(factory(nullptr, kAudioServerPlugInTypeUUID));
    assert(driver && *driver);
    void *queried = nullptr;
    assert((*driver)->QueryInterface(driver, CFUUIDGetUUIDBytes(kAudioServerPlugInDriverInterfaceUUID), &queried) == S_OK);
    assert(queried == driver);
    assert((*driver)->Initialize(driver, &host) == noErr);
    properties();
    admission();
    audioAndLifecycle();
    clientBoundaryPrivacy();
    concurrentRing();
    (*driver)->Release(driver);
    (*driver)->Release(driver);
    CFRelease(bundle);
    std::puts("PASS: client admission, factory, HAL properties, fixed format, timestamps, loopback, lifecycle, concurrent readers");
    return 0;
}
