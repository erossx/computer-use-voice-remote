// Original CoreAudio AudioServerPlugIn implementation using the public macOS SDK.
#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CFPlugInCOM.h>
#include <mach/mach_time.h>
#include <algorithm>
#include <array>
#include <atomic>
#include <cstring>
#include <mutex>
#include "Loopback.hpp"

namespace {
constexpr AudioObjectID deviceID = 2, inputID = 3, outputID = 4;
constexpr Float64 sampleRate = 48000;
// The current SDK requires a zero timestamp period of at least 10923 frames.
constexpr UInt32 timestampPeriod = 16384;
constexpr UInt32 maxClients = 256;

AudioServerPlugInDriverInterface interface;
AudioServerPlugInDriverInterface *interfacePointer = &interface;
AudioServerPlugInDriverRef driver = &interfacePointer;
AudioServerPlugInHostRef host = nullptr;
std::atomic<UInt32> references{1};
std::atomic<UInt32> runningCount{0};
std::atomic<UInt32> inputActive{1}, outputActive{1};
std::mutex controlMutex;
// The realtime callback never locks the control mutex.
static_assert(std::atomic<UInt32>::is_always_lock_free);
std::array<std::atomic<UInt32>, maxClients> runningClients{};
struct ClientAdmission { UInt32 id = 0; pid_t pid = 0; bool allowed = false; };
std::array<ClientAdmission, maxClients> admittedClients{};
UInt64 clockAnchor = 0;
double ticksPerFrame = 1;
skydive::Loopback loopback;

bool valid(AudioServerPlugInDriverRef ref) { return ref == driver; }
bool objectExists(AudioObjectID id) {
    return id == kAudioObjectPlugInObject || id == deviceID || id == inputID || id == outputID;
}
bool stream(AudioObjectID id) { return id == inputID || id == outputID; }
bool ioScope(AudioObjectPropertyScope scope) {
    return scope == kAudioObjectPropertyScopeInput || scope == kAudioObjectPropertyScopeOutput;
}
AudioStreamBasicDescription format() {
    return {sampleRate, kAudioFormatLinearPCM, kAudioFormatFlagsNativeFloatPacked,
            8, 1, 8, 2, 32, 0};
}

bool has(AudioObjectID id, const AudioObjectPropertyAddress *address) {
    if (!objectExists(id) || !address || address->mElement != kAudioObjectPropertyElementMain)
        return false;
    const auto scope = address->mScope;
    const auto selector = address->mSelector;
    if (scope != kAudioObjectPropertyScopeGlobal && !(id == deviceID && ioScope(scope)))
        return false;
    if (selector == kAudioObjectPropertyOwnedObjects) return true;
    if (scope == kAudioObjectPropertyScopeGlobal) {
        switch (selector) {
            case kAudioObjectPropertyBaseClass:
            case kAudioObjectPropertyClass:
            case kAudioObjectPropertyOwner:
            case kAudioObjectPropertyName:
            case kAudioObjectPropertyManufacturer: return true;
        }
    }
    if (id == kAudioObjectPlugInObject) {
        switch (selector) {
            case kAudioPlugInPropertyBundleID:
            case kAudioPlugInPropertyDeviceList:
            case kAudioPlugInPropertyTranslateUIDToDevice:
            case kAudioPlugInPropertyBoxList:
            case kAudioPlugInPropertyTranslateUIDToBox:
            case kAudioPlugInPropertyResourceBundle: return true;
            default: return false;
        }
    }
    if (id == deviceID) {
        switch (selector) {
            case kAudioDevicePropertyStreams:
            case kAudioObjectPropertyControlList: return true;
            case kAudioDevicePropertyDeviceCanBeDefaultDevice:
            case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
            case kAudioDevicePropertyLatency:
            case kAudioDevicePropertySafetyOffset:
            case kAudioDevicePropertyPreferredChannelsForStereo:
            case kAudioDevicePropertyPreferredChannelLayout: return ioScope(scope);
            case kAudioDevicePropertyDeviceUID:
            case kAudioDevicePropertyModelUID:
            case kAudioDevicePropertyTransportType:
            case kAudioDevicePropertyRelatedDevices:
            case kAudioDevicePropertyClockDomain:
            case kAudioDevicePropertyDeviceIsAlive:
            case kAudioDevicePropertyDeviceIsRunning:
            case kAudioDevicePropertyNominalSampleRate:
            case kAudioDevicePropertyAvailableNominalSampleRates:
            case kAudioDevicePropertyIsHidden:
            case kAudioDevicePropertyZeroTimeStampPeriod:
            case kAudioDevicePropertyClockAlgorithm:
            case kAudioDevicePropertyClockIsStable:
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 270300
            case kAudioDevicePropertyWantsControlsRestored:
            case kAudioDevicePropertyWantsStreamFormatsRestored:
#endif
                return scope == kAudioObjectPropertyScopeGlobal;
            default: return false;
        }
    }
    switch (selector) {
        case kAudioStreamPropertyIsActive:
        case kAudioStreamPropertyDirection:
        case kAudioStreamPropertyTerminalType:
        case kAudioStreamPropertyStartingChannel:
        case kAudioStreamPropertyLatency:
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat:
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats: return true;
        default: return false;
    }
}

bool settable(AudioObjectID id, AudioObjectPropertySelector selector) {
    if (id == deviceID) return selector == kAudioDevicePropertyNominalSampleRate;
    return stream(id) && (selector == kAudioStreamPropertyIsActive ||
                         selector == kAudioStreamPropertyVirtualFormat ||
                         selector == kAudioStreamPropertyPhysicalFormat);
}

// The HAL is allowed to request only a prefix of an array property.
struct Destination {
    UInt32 capacity;
    UInt32 *used;
    void *data;
    bool sizing;
    template<typename T> OSStatus scalar(const T &value) const {
        if (sizing) { *used = sizeof(T); return noErr; }
        if (capacity < sizeof(T) || !data) return kAudioHardwareBadPropertySizeError;
        std::memcpy(data, &value, sizeof(T));
        *used = sizeof(T);
        return noErr;
    }
    template<typename T> OSStatus list(const T *values, UInt32 count) const {
        if (sizing) { *used = count * sizeof(T); return noErr; }
        count = std::min(count, capacity / UInt32(sizeof(T)));
        if (count && !data) return kAudioHardwareBadPropertySizeError;
        if (count) std::memcpy(data, values, count * sizeof(T));
        *used = count * sizeof(T);
        return noErr;
    }
    OSStatus string(CFStringRef value) const {
        const auto status = scalar(value);
        if (!sizing && status == noErr) CFRetain(value);
        return status;
    }
};

OSStatus objects(const Destination &out, const AudioObjectID *ids, UInt32 count,
                 AudioClassID objectClass, UInt32 qualifierSize, const void *qualifier) {
    if (qualifierSize) {
        if (!qualifier || qualifierSize % sizeof(AudioClassID))
            return kAudioHardwareBadPropertySizeError;
        bool matches = false;
        for (UInt32 i = 0; i < qualifierSize / sizeof(AudioClassID); ++i) {
            AudioClassID requested;
            std::memcpy(&requested, static_cast<const char *>(qualifier) + i * sizeof(requested),
                        sizeof(requested));
            matches |= requested == objectClass || requested == kAudioObjectClassID;
        }
        if (!matches) count = 0;
    }
    return out.list(ids, count);
}

OSStatus property(AudioObjectID id, const AudioObjectPropertyAddress &a,
                  UInt32 qualifierSize, const void *qualifier, const Destination &out) {
    switch (a.mSelector) {
        case kAudioObjectPropertyBaseClass: return out.scalar<UInt32>(kAudioObjectClassID);
        case kAudioObjectPropertyClass:
            return out.scalar<UInt32>(id == kAudioObjectPlugInObject ? kAudioPlugInClassID :
                                     id == deviceID ? kAudioDeviceClassID : kAudioStreamClassID);
        case kAudioObjectPropertyOwner:
            return out.scalar<UInt32>(id == kAudioObjectPlugInObject ? kAudioObjectUnknown :
                                     id == deviceID ? kAudioObjectPlugInObject : deviceID);
        case kAudioObjectPropertyName:
            return out.string(id == inputID ? CFSTR("Airo Mic Input") :
                              id == outputID ? CFSTR("Airo Mic Feed") : CFSTR("Airo Mic"));
        case kAudioObjectPropertyManufacturer: return out.string(CFSTR("LeesLab"));
        case kAudioObjectPropertyOwnedObjects: {
            if (id == kAudioObjectPlugInObject)
                return objects(out, &deviceID, 1, kAudioDeviceClassID, qualifierSize, qualifier);
            if (id == deviceID) {
                AudioObjectID ids[2] = {inputID, outputID};
                UInt32 count = 2;
                if (ioScope(a.mScope)) {
                    ids[0] = a.mScope == kAudioObjectPropertyScopeInput ? inputID : outputID;
                    count = 1;
                }
                return objects(out, ids, count, kAudioStreamClassID, qualifierSize, qualifier);
            }
            return out.list<AudioObjectID>(nullptr, 0);
        }
        case kAudioPlugInPropertyBundleID: return out.string(CFSTR("com.leeslab.skydiveRemote.driver"));
        case kAudioPlugInPropertyResourceBundle: return out.string(CFSTR(""));
        case kAudioPlugInPropertyDeviceList: return out.list(&deviceID, 1);
        case kAudioPlugInPropertyBoxList: return out.list<AudioObjectID>(nullptr, 0);
        case kAudioPlugInPropertyTranslateUIDToDevice:
        case kAudioPlugInPropertyTranslateUIDToBox: {
            if (out.sizing) return out.scalar<AudioObjectID>(kAudioObjectUnknown);
            if (qualifierSize != sizeof(CFStringRef) || !qualifier)
                return kAudioHardwareBadPropertySizeError;
            CFStringRef uid;
            std::memcpy(&uid, qualifier, sizeof(uid));
            if (!uid || CFGetTypeID(uid) != CFStringGetTypeID())
                return kAudioHardwareIllegalOperationError;
            const bool matches = a.mSelector == kAudioPlugInPropertyTranslateUIDToDevice &&
                                 CFEqual(uid, CFSTR("com.leeslab.skydiveRemote.mic"));
            return out.scalar<AudioObjectID>(matches ? deviceID : kAudioObjectUnknown);
        }
        case kAudioDevicePropertyDeviceUID: return out.string(CFSTR("com.leeslab.skydiveRemote.mic"));
        case kAudioDevicePropertyModelUID: return out.string(CFSTR("com.leeslab.skydiveRemote.mic.model"));
        case kAudioDevicePropertyTransportType: return out.scalar<UInt32>(kAudioDeviceTransportTypeVirtual);
        case kAudioDevicePropertyRelatedDevices: return out.list(&deviceID, 1);
        case kAudioDevicePropertyLatency:
            return out.scalar<UInt32>(id == deviceID && a.mScope == kAudioObjectPropertyScopeInput
                ? skydive::Loopback::inputDelay : 0);
        case kAudioDevicePropertyClockDomain:
        case kAudioDevicePropertyIsHidden:
        case kAudioDevicePropertySafetyOffset:
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 270300
        case kAudioDevicePropertyWantsControlsRestored:
        case kAudioDevicePropertyWantsStreamFormatsRestored:
#endif
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice: return out.scalar<UInt32>(0);
        case kAudioDevicePropertyDeviceIsAlive:
        case kAudioDevicePropertyClockIsStable:
        case kAudioStreamPropertyStartingChannel: return out.scalar<UInt32>(1);
        case kAudioDevicePropertyDeviceIsRunning: return out.scalar<UInt32>(runningCount.load() != 0);
        case kAudioDevicePropertyDeviceCanBeDefaultDevice:
            return out.scalar<UInt32>(a.mScope == kAudioObjectPropertyScopeInput);
        case kAudioDevicePropertyStreams: {
            const AudioObjectID ids[2] = {inputID, outputID};
            if (a.mScope == kAudioObjectPropertyScopeInput) return out.list(&inputID, 1);
            if (a.mScope == kAudioObjectPropertyScopeOutput) return out.list(&outputID, 1);
            return out.list(ids, 2);
        }
        case kAudioObjectPropertyControlList: return out.list<AudioObjectID>(nullptr, 0);
        case kAudioDevicePropertyNominalSampleRate: return out.scalar(sampleRate);
        case kAudioDevicePropertyAvailableNominalSampleRates:
            return out.scalar(AudioValueRange{sampleRate, sampleRate});
        case kAudioDevicePropertyZeroTimeStampPeriod: return out.scalar(timestampPeriod);
        case kAudioDevicePropertyClockAlgorithm: return out.scalar<UInt32>(kAudioDeviceClockAlgorithmRaw);
        case kAudioDevicePropertyPreferredChannelsForStereo: {
            const UInt32 channels[2] = {1, 2};
            return out.list(channels, 2);
        }
        case kAudioDevicePropertyPreferredChannelLayout: {
            struct Layout { AudioChannelLayoutTag tag; AudioChannelBitmap bitmap; UInt32 count; };
            return out.scalar(Layout{kAudioChannelLayoutTag_Stereo, 0, 0});
        }
        case kAudioStreamPropertyIsActive:
            return out.scalar(id == inputID ? inputActive.load() : outputActive.load());
        case kAudioStreamPropertyDirection: return out.scalar<UInt32>(id == inputID);
        case kAudioStreamPropertyTerminalType:
            return out.scalar<UInt32>(id == inputID ? kAudioStreamTerminalTypeMicrophone : kAudioStreamTerminalTypeLine);
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat: return out.scalar(format());
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats:
            return out.scalar(AudioStreamRangedDescription{format(), {sampleRate, sampleRate}});
        default: return kAudioHardwareUnknownPropertyError;
    }
}

HRESULT query(void *ref, REFIID uuidBytes, LPVOID *result) {
    if (ref != driver || !result) return E_NOINTERFACE;
    *result = nullptr;
    CFUUIDRef uuid = CFUUIDCreateFromUUIDBytes(nullptr, uuidBytes);
    const bool matches = CFEqual(uuid, IUnknownUUID) || CFEqual(uuid, kAudioServerPlugInDriverInterfaceUUID);
    CFRelease(uuid);
    if (!matches) return E_NOINTERFACE;
    references.fetch_add(1);
    *result = driver;
    return S_OK;
}
ULONG addRef(void *ref) { return ref == driver ? references.fetch_add(1) + 1 : 0; }
ULONG release(void *ref) {
    if (ref != driver) return 0;
    UInt32 previous = references.load();
    while (previous && !references.compare_exchange_weak(previous, previous - 1)) {}
    return previous ? previous - 1 : 0;
}
OSStatus initialize(AudioServerPlugInDriverRef ref, AudioServerPlugInHostRef newHost) {
    if (!valid(ref) || !newHost) return kAudioHardwareIllegalOperationError;
    std::lock_guard<std::mutex> guard(controlMutex);
    if (host) return host == newHost ? noErr : kAudioHardwareIllegalOperationError;
    mach_timebase_info_data_t timebase{};
    mach_timebase_info(&timebase);
    ticksPerFrame = 1.0e9 * timebase.denom / timebase.numer / sampleRate;
    clockAnchor = mach_absolute_time();
    host = newHost;
    return noErr;
}
OSStatus createDevice(AudioServerPlugInDriverRef, CFDictionaryRef,
                      const AudioServerPlugInClientInfo *, AudioObjectID *) {
    return kAudioHardwareUnsupportedOperationError;
}
OSStatus destroyDevice(AudioServerPlugInDriverRef, AudioObjectID) {
    return kAudioHardwareUnsupportedOperationError;
}
// Supplemental admission for client-specific HAL starts. Host ID 0 is reserved
// by the SDK and must remain usable for host-owned shared IO. Bundle metadata
// is not signature authentication; the bridge independently validates processes.
bool allowedBundle(CFStringRef bundle) {
    return bundle && (CFEqual(bundle, CFSTR("com.leeslab.voiceRemote.bridge")) ||
                      CFEqual(bundle, CFSTR("com.openai.sky.dive")) ||
                      CFEqual(bundle, CFSTR("com.apple.replayd")));
}
OSStatus addDeviceClient(AudioServerPlugInDriverRef ref, AudioObjectID id,
                         const AudioServerPlugInClientInfo *info) {
    if (!valid(ref) || id != deviceID || !info) return kAudioHardwareBadObjectError;
    if (info->mClientID == kAudioServerPlugInHostClientID) return noErr;
    std::lock_guard<std::mutex> guard(controlMutex);
    ClientAdmission *slot = nullptr;
    for (auto &entry : admittedClients) {
        if (entry.id == info->mClientID) { slot = &entry; break; }
        if (!entry.id && !slot) slot = &entry;
    }
    if (!slot) return kAudioHardwareIllegalOperationError;
    const bool allowed = info->mProcessID > 0 && allowedBundle(info->mBundleID);
    // Do not replace the identity of an already-running client.
    for (UInt32 i = 0; i < runningCount.load(); ++i)
        if (runningClients[i] == info->mClientID)
            return slot->pid == info->mProcessID && slot->allowed == allowed
                ? noErr : kAudioHardwareIllegalOperationError;
    *slot = {info->mClientID, info->mProcessID, allowed};
    return noErr; // Enumeration remains allowed; StartIO enforces admission.
}
OSStatus removeDeviceClient(AudioServerPlugInDriverRef ref, AudioObjectID id,
                            const AudioServerPlugInClientInfo *info) {
    if (!valid(ref) || id != deviceID || !info) return kAudioHardwareBadObjectError;
    if (info->mClientID == kAudioServerPlugInHostClientID) return noErr;
    std::lock_guard<std::mutex> guard(controlMutex);
    for (auto &entry : admittedClients)
        if (entry.id == info->mClientID) entry = {};
    const UInt32 count = runningCount.load();
    for (UInt32 i = 0; i < count; ++i) {
        if (runningClients[i] != info->mClientID) continue;
        runningClients[i] = runningClients[count - 1].load();
        runningCount.store(count - 1);
        loopback.invalidate();
        break;
    }
    return noErr;
}
OSStatus configuration(AudioServerPlugInDriverRef ref, AudioObjectID id, UInt64, void *) {
    return valid(ref) && id == deviceID ? kAudioHardwareUnsupportedOperationError : kAudioHardwareBadObjectError;
}
Boolean hasProperty(AudioServerPlugInDriverRef ref, AudioObjectID id, pid_t,
                    const AudioObjectPropertyAddress *address) {
    return valid(ref) && has(id, address);
}
OSStatus isSettable(AudioServerPlugInDriverRef ref, AudioObjectID id, pid_t,
                    const AudioObjectPropertyAddress *address, Boolean *result) {
    if (!valid(ref) || !objectExists(id)) return kAudioHardwareBadObjectError;
    if (!address || !result) return kAudioHardwareIllegalOperationError;
    if (!has(id, address)) return kAudioHardwareUnknownPropertyError;
    *result = settable(id, address->mSelector);
    return noErr;
}
OSStatus getSize(AudioServerPlugInDriverRef ref, AudioObjectID id, pid_t,
                 const AudioObjectPropertyAddress *address, UInt32 qSize, const void *q,
                 UInt32 *size) {
    if (!valid(ref) || !objectExists(id)) return kAudioHardwareBadObjectError;
    if (!address || !size) return kAudioHardwareIllegalOperationError;
    *size = 0;
    if (!has(id, address)) return kAudioHardwareUnknownPropertyError;
    return property(id, *address, qSize, q, {0, size, nullptr, true});
}
OSStatus getData(AudioServerPlugInDriverRef ref, AudioObjectID id, pid_t,
                 const AudioObjectPropertyAddress *address, UInt32 qSize, const void *q,
                 UInt32 capacity, UInt32 *size, void *data) {
    if (!valid(ref) || !objectExists(id)) return kAudioHardwareBadObjectError;
    if (!address || !size) return kAudioHardwareIllegalOperationError;
    *size = 0;
    if (!has(id, address)) return kAudioHardwareUnknownPropertyError;
    return property(id, *address, qSize, q, {capacity, size, data, false});
}
OSStatus setData(AudioServerPlugInDriverRef ref, AudioObjectID id, pid_t,
                 const AudioObjectPropertyAddress *a, UInt32, const void *,
                 UInt32 size, const void *data) {
    if (!valid(ref) || !objectExists(id)) return kAudioHardwareBadObjectError;
    if (!a || !data) return kAudioHardwareIllegalOperationError;
    if (!has(id, a)) return kAudioHardwareUnknownPropertyError;
    if (!settable(id, a->mSelector)) return kAudioHardwareUnsupportedOperationError;
    if (a->mSelector == kAudioDevicePropertyNominalSampleRate) {
        if (size != sizeof(Float64)) return kAudioHardwareBadPropertySizeError;
        Float64 rate;
        std::memcpy(&rate, data, sizeof(rate));
        return rate == sampleRate ? noErr : kAudioHardwareIllegalOperationError;
    }
    if (a->mSelector == kAudioStreamPropertyIsActive) {
        if (size != sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
        UInt32 active;
        std::memcpy(&active, data, sizeof(active));
        if (active > 1) return kAudioHardwareIllegalOperationError;
        auto &state = id == inputID ? inputActive : outputActive;
        if (state.exchange(active) != active) {
            loopback.invalidate();
            if (host) host->PropertiesChanged(host, id, 1, a);
        }
        return noErr;
    }
    if (size != sizeof(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
    AudioStreamBasicDescription candidate;
    std::memcpy(&candidate, data, sizeof(candidate));
    const auto expected = format();
    return candidate.mSampleRate == expected.mSampleRate &&
        candidate.mFormatID == expected.mFormatID && candidate.mFormatFlags == expected.mFormatFlags &&
        candidate.mBytesPerPacket == expected.mBytesPerPacket &&
        candidate.mFramesPerPacket == expected.mFramesPerPacket &&
        candidate.mBytesPerFrame == expected.mBytesPerFrame &&
        candidate.mChannelsPerFrame == expected.mChannelsPerFrame &&
        candidate.mBitsPerChannel == expected.mBitsPerChannel ? noErr : kAudioDeviceUnsupportedFormatError;
}

OSStatus startIO(AudioServerPlugInDriverRef ref, AudioObjectID id, UInt32 client) {
    if (!valid(ref) || id != deviceID) return kAudioHardwareBadObjectError;
    std::lock_guard<std::mutex> guard(controlMutex);
    if (!host) return kAudioHardwareIllegalOperationError;
    if (client != kAudioServerPlugInHostClientID) {
        const auto found = std::find_if(admittedClients.begin(), admittedClients.end(),
            [client](const ClientAdmission &entry) { return entry.id == client && entry.allowed; });
        if (found == admittedClients.end()) return kAudioHardwareIllegalOperationError;
    }
    const UInt32 count = runningCount.load();
    for (UInt32 i = 0; i < count; ++i)
        if (runningClients[i] == client) return noErr;
    if (count == maxClients) return kAudioHardwareIllegalOperationError;
    // A newly observed consumer must not inherit buffered audio from before
    // its start. Shared host callbacks remain supported, not exclusive.
    loopback.invalidate();
    runningClients[count] = client;
    runningCount.store(count + 1);
    return noErr;
}
OSStatus stopIO(AudioServerPlugInDriverRef ref, AudioObjectID id, UInt32 client) {
    if (!valid(ref) || id != deviceID) return kAudioHardwareBadObjectError;
    std::lock_guard<std::mutex> guard(controlMutex);
    const UInt32 count = runningCount.load();
    for (UInt32 i = 0; i < count; ++i) {
        if (runningClients[i] != client) continue;
        runningClients[i] = runningClients[count - 1].load();
        runningCount.store(count - 1);
        loopback.invalidate();
        return noErr;
    }
    return kAudioHardwareIllegalOperationError;
}
OSStatus timestamp(AudioServerPlugInDriverRef ref, AudioObjectID id, UInt32,
                   Float64 *sampleTime, UInt64 *hostTime, UInt64 *seed) {
    if (!valid(ref) || id != deviceID) return kAudioHardwareBadObjectError;
    if (!sampleTime || !hostTime || !seed) return kAudioHardwareIllegalOperationError;
    const UInt64 now = mach_absolute_time();
    const double periodTicks = ticksPerFrame * timestampPeriod;
    const UInt64 periods = static_cast<UInt64>(double(now - clockAnchor) / periodTicks);
    *sampleTime = double(periods) * timestampPeriod;
    *hostTime = clockAnchor + static_cast<UInt64>(double(periods) * periodTicks);
    // A continuously running mach clock keeps its timeline across all client starts.
    *seed = 1;
    return noErr;
}
OSStatus willDo(AudioServerPlugInDriverRef ref, AudioObjectID id, UInt32, UInt32 operation,
                Boolean *will, Boolean *inPlace) {
    if (!valid(ref) || id != deviceID) return kAudioHardwareBadObjectError;
    if (!will || !inPlace) return kAudioHardwareIllegalOperationError;
    *will = operation == kAudioServerPlugInIOOperationReadInput ||
            operation == kAudioServerPlugInIOOperationWriteMix;
    *inPlace = true;
    return noErr;
}
OSStatus beginEnd(AudioServerPlugInDriverRef ref, AudioObjectID id, UInt32, UInt32,
                  UInt32 frames, const AudioServerPlugInIOCycleInfo *) {
    if (!valid(ref) || id != deviceID) return kAudioHardwareBadObjectError;
    return frames <= skydive::Loopback::maximumFrames ? noErr : kAudioHardwareIllegalOperationError;
}
OSStatus doIO(AudioServerPlugInDriverRef ref, AudioObjectID id, AudioObjectID streamID,
              UInt32 client, UInt32 operation, UInt32 frames,
              const AudioServerPlugInIOCycleInfo *cycle, void *buffer, void *) {
    if (!valid(ref) || id != deviceID) return kAudioHardwareBadObjectError;
    const bool reading = operation == kAudioServerPlugInIOOperationReadInput;
    if ((!reading && operation != kAudioServerPlugInIOOperationWriteMix) ||
        (reading ? streamID != inputID : streamID != outputID))
        return kAudioHardwareUnsupportedOperationError;
    if (frames > skydive::Loopback::maximumFrames || !cycle || (!buffer && frames))
        return kAudioHardwareIllegalOperationError;
    if (!frames) return noErr;
    if (reading) std::memset(buffer, 0, size_t(frames) * 8);
    const auto &time = reading ? cycle->mInputTime : cycle->mOutputTime;
    uint64_t first = 0;
    if (!(time.mFlags & kAudioTimeStampSampleTimeValid) ||
        !skydive::Loopback::frameTime(time.mSampleTime, frames, first))
        return noErr; // clock resynchronization and pre-roll are silent
    const uint64_t epoch = loopback.epoch();
    const auto count = runningCount.load();
    if (!count || !inputActive.load() || !outputActive.load()) return noErr;
    // Host-owned mixed IO may use ID zero independently of the initiating
    // StartIO client. For a specific client, require a live admission.
    if (client != kAudioServerPlugInHostClientID) {
        UInt32 i = 0;
        while (i < count && runningClients[i].load() != client) ++i;
        if (i == count || epoch != loopback.epoch()) return noErr;
    }
    if (reading) loopback.read(first, frames, static_cast<float *>(buffer), epoch);
    else loopback.write(first + skydive::Loopback::inputDelay, frames, static_cast<const float *>(buffer), epoch);
    return noErr;
}

struct InterfaceInitializer {
    InterfaceInitializer() {
        interface = {nullptr, query, addRef, release, initialize, createDevice, destroyDevice,
            addDeviceClient, removeDeviceClient, configuration, configuration, hasProperty, isSettable,
            getSize, getData, setData, startIO, stopIO, timestamp, willDo, beginEnd, doIO, beginEnd};
    }
} interfaceInitializer;
} // namespace

extern "C" __attribute__((visibility("default")))
void *SkydiveFactory(CFAllocatorRef, CFUUIDRef type) {
    if (!type || !CFEqual(type, kAudioServerPlugInTypeUUID)) return nullptr;
    addRef(driver);
    return driver;
}
