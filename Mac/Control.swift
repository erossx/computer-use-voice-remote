import Foundation
import CoreAudio
import AppKit

let sys = AudioObjectID(kAudioObjectSystemObject)
let global = kAudioObjectPropertyScopeGlobal
let input = kAudioObjectPropertyScopeInput
let output = kAudioObjectPropertyScopeOutput
func property(_ key: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector:key, mScope:scope, mElement:kAudioObjectPropertyElementMain)
}
func ids(_ obj: AudioObjectID, _ key:AudioObjectPropertySelector, _ scope:AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [UInt32]? {
    var p = property(key,scope)
    var sz:UInt32=0
    guard AudioObjectGetPropertyDataSize(obj,&p,0,nil,&sz) == 0 else { return nil }
    if sz == 0 {return []}
    guard sz % 4 == 0 else { return nil }
    var ans = [UInt32](repeating:0,count:Int(sz)/4)
    guard AudioObjectGetPropertyData(obj,&p,0,nil,&sz,&ans) == 0 else {return nil}
    guard sz % 4 == 0, Int(sz)/4 <= ans.count else { return nil }
    return Array(ans.prefix(Int(sz)/4))
}
func getName(_ obj:AudioObjectID, _ key:AudioObjectPropertySelector = kAudioObjectPropertyName)->String {
    var p = property(key)
    var str:Unmanaged<CFString>?
    var sz = UInt32(MemoryLayout.size(ofValue:str))
    guard AudioObjectGetPropertyData(obj,&p,0,nil,&sz,&str) == 0, let s=str else{return "?"}
    return s.takeRetainedValue() as String
}
import Cocoa
import ApplicationServices
func attr(_ x: AXUIElement, _ k: String) -> CFTypeRef? {
 var v: CFTypeRef?
 guard AXUIElementCopyAttributeValue(x, k as CFString, &v) == .success else { return nil }
 return v
}
func children(_ e:AXUIElement) -> [AXUIElement]{attr(e,"AXChildren") as? [AXUIElement] ?? []}
func name(_ e:AXUIElement) -> String{attr(e,"AXTitle") as? String ?? ""}
let diveID="com.openai.sky.dive"
func menuItems()->[AXUIElement] {
 guard let a=NSRunningApplication.runningApplications(withBundleIdentifier:diveID).first else{return []}
 let app=AXUIElementCreateApplication(a.processIdentifier)
 AXUIElementSetMessagingTimeout(app,0.35)
 guard let bar=attr(app,"AXMenuBar") else{return []}
 return children(bar as! AXUIElement).filter{name($0)=="Session"}.flatMap(children).flatMap(children)
}
@discardableResult func press(_ names:[String])->Bool {
 guard let e=menuItems().first(where:{names.contains(name($0)) && (attr($0,"AXEnabled") as? Bool)==true}) else{return false}
 return AXUIElementPerformAction(e,"AXPress" as CFString) == .success
}
var currentInput:UInt32 { ids(sys,kAudioHardwarePropertyDefaultInputDevice)?.first ?? 0 }
func selectInput(_ d:UInt32)->Bool {
 var a=property(kAudioHardwarePropertyDefaultInputDevice), id=d
 return d != 0 && AudioObjectSetPropertyData(sys,&a,0,nil,4,&id)==0
}
enum VirtualMic {
    static let uid = "com.leeslab.skydiveRemote.mic"
    static let title = "Airo Mic"

    static func matches(_ device: AudioObjectID) -> Bool {
        getName(device, kAudioDevicePropertyDeviceUID) == uid && getName(device) == title
    }
}
var virtualMicID: AudioObjectID {
    (ids(sys,kAudioHardwarePropertyDevices) ?? []).first {
        VirtualMic.matches($0) &&
        ids($0,kAudioDevicePropertyDeviceIsAlive) == [1] &&
        ids($0,kAudioDevicePropertyStreams,input)?.isEmpty == false &&
        ids($0,kAudioDevicePropertyStreams,output)?.isEmpty == false
    } ?? kAudioObjectUnknown
}
func activeInputs()->[UInt32]? {
 guard let ps=ids(sys,kAudioHardwarePropertyProcessObjectList) else{return nil}
 var result=[UInt32]()
 for p in ps where getName(p,kAudioProcessPropertyBundleID).hasPrefix(diveID) {
 guard let running=ids(p,kAudioProcessPropertyIsRunningInput)?.first else{return nil}
 if running != 0 {
 guard let devices=ids(p,kAudioProcessPropertyDevices,input), !devices.isEmpty else{return nil}
 result+=devices
 }
 }
 return result
}

func capturing(_ device:UInt32)->Bool {
 guard let ps=ids(sys,kAudioHardwarePropertyProcessObjectList) else{return false}
 return ps.contains { p in
 let bundle=getName(p,kAudioProcessPropertyBundleID)
 return (bundle==diveID || bundle=="com.apple.replayd") && ids(p,kAudioProcessPropertyIsRunningInput)==[1] && ids(p,kAudioProcessPropertyDevices,input)==[device]
 }
}

func canControlSkydive(prompt: Bool = false) -> Bool {
    var options: [String: Any] = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt]
    if #available(macOS 27.3, *) {
        #if compiler(>=6.4)
        options[kAXTrustedCheckOptionTargetBundleIdentifier as String] = diveID
        #else
        // Older SDKs lack per-app authorization. Never request broader access as a fallback.
        return false
        #endif
    }
    return AXIsProcessTrustedWithOptions(options as CFDictionary)
}

// Core Audio presents separate input and output devices for some Bluetooth models.
func airPodsInput() -> UInt32? {
    guard let out = ids(sys,kAudioHardwarePropertyDefaultOutputDevice)?.first else {return nil}
    let label = getName(out).lowercased()
    guard label.contains("airpods") || label.contains("에어팟") else {return nil}
    func bluetooth(_ id:UInt32) -> Bool {
        guard let transport = ids(id,kAudioDevicePropertyTransportType)?.first else {return false}
        return [kAudioDeviceTransportTypeBluetooth,kAudioDeviceTransportTypeBluetoothLE].contains(transport)
    }
    guard bluetooth(out) else {return nil}
    let matches = (ids(sys,kAudioHardwarePropertyDevices) ?? []).filter {
        bluetooth($0) && getName($0).lowercased() == label &&
        ids($0,kAudioDevicePropertyStreams,input)?.isEmpty == false &&
        ids($0,kAudioDevicePropertyDeviceIsAlive) == [1]
    }
    return matches.count == 1 ? matches.first : nil
}

// The session snapshot is also checked at every start, not just notifications.
// Missing console/lock information must never authorize microphone access.
var macSessionUnlocked: Bool {
    guard let session = CGSessionCopyCurrentDictionary() as? [String: Any],
          let onConsole = session[kCGSessionOnConsoleKey as String] as? Bool,
          let loggedIn = session[kCGSessionLoginDoneKey as String] as? Bool else { return false }
    // CoreGraphics omits this optional flag in an unlocked console session.
    if let rawLock = session["CGSSessionScreenIsLocked"] {
        guard let locked = rawLock as? Bool else { return false }
        return onConsole && loggedIn && !locked
    }
    return onConsole && loggedIn
}
