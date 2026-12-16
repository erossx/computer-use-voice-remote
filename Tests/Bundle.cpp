// Verify the actual app's CFPlugIn type, factory and COM interface before install.
#include <CoreAudio/AudioServerPlugIn.h>
#include <cassert>
#include <cstring>
#include <cstdio>

int main(int argc, char **argv) {
    assert(argc == 2);
    auto url = CFURLCreateFromFileSystemRepresentation(nullptr,
        reinterpret_cast<const UInt8 *>(argv[1]), strlen(argv[1]), true);
    assert(url);
    auto plugin = CFPlugInCreate(nullptr, url);
    assert(plugin);
    auto factories = CFPlugInFindFactoriesForPlugInTypeInPlugIn(kAudioServerPlugInTypeUUID, plugin);
    assert(factories && CFArrayGetCount(factories) == 1);
    auto factory = static_cast<CFUUIDRef>(CFArrayGetValueAtIndex(factories, 0));
    auto instance = static_cast<IUnknownVTbl **>(CFPlugInInstanceCreate(nullptr, factory, kAudioServerPlugInTypeUUID));
    assert(instance);
    AudioServerPlugInDriverRef driver = nullptr;
    assert((*instance)->QueryInterface(instance,CFUUIDGetUUIDBytes(kAudioServerPlugInDriverInterfaceUUID),
        reinterpret_cast<void **>(&driver)) == S_OK && driver);
    (*instance)->Release(instance);
    AudioServerPlugInHostInterface host{};
    assert((*driver)->Initialize(driver,&host) == noErr);
    AudioObjectPropertyAddress prop{kAudioPlugInPropertyDeviceList,kAudioObjectPropertyScopeGlobal,0};
    AudioObjectID device = 0;
    UInt32 size = 0;
    assert((*driver)->GetPropertyData(driver,kAudioObjectPlugInObject,0,&prop,0,nullptr,sizeof(device),&size,&device)==noErr);
    assert(size == sizeof(device) && device != 0);
    prop.mSelector = kAudioDevicePropertyDeviceUID;
    CFStringRef uid = nullptr;
    assert((*driver)->GetPropertyData(driver,device,0,&prop,0,nullptr,sizeof(uid),&size,&uid)==noErr);
    assert(uid && CFEqual(uid,CFSTR("com.leeslab.skydiveRemote.mic")));
    CFRelease(uid);
    (*driver)->Release(driver);
    CFRelease(factories);
    CFRelease(plugin);
    CFRelease(url);
    puts("PASS bundle discovery, factory, interface and microphone UID");
}
