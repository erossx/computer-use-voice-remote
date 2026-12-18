import CoreAudio
import Foundation
import Security

/// Core Audio's numeric IDs can be reused after a Bluetooth reconnect or restart.
struct InputRecovery {
    private let defaults: UserDefaults
    private let routedKey = "airo.routedInputUID.v1"
    private let key = "airo.pendingInputUID.v1"
    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    // The signed Sound Settings meter observes the selected input while the
    // user has the panel open. Do not treat an arbitrary bundle ID as trusted.
    private func settingsMeter(_ process: UInt32) -> Bool {
        guard let pid = ids(process, kAudioProcessPropertyPID)?.first, pid > 0 else { return false }
        var code: SecCode?
        var requirement: SecRequirement?
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: NSNumber(value: pid)] as CFDictionary, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString("anchor apple and identifier \"com.apple.Sound-Settings.extension\"" as CFString, [], &requirement) == errSecSuccess, let requirement else { return false }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }

    func remember(_ id: UInt32, routedTo device: UInt32? = nil) {
        guard id != 0 else { return }
        let uid = getName(id, kAudioDevicePropertyDeviceUID)
        guard uid != VirtualMic.uid, !uid.isEmpty, uid != "?" else { return }
        if let device {
            let destination = getName(device, kAudioDevicePropertyDeviceUID)
            guard !destination.isEmpty, destination != "?" else {return}
            defaults.set(destination, forKey: routedKey)
        } else { defaults.removeObject(forKey: routedKey) }
        defaults.set(uid, forKey: key)
    }

    // Called on startup and after stopping. A driver upgrade can change the display
    // name (Nimvoca Mic -> Airo Mic), so only compare its permanent UID.
    @discardableResult
    func restore() -> Bool {
        let selected = currentInput
        guard selected != 0 else { return false }
        let uid = getName(selected, kAudioDevicePropertyDeviceUID)
        guard !uid.isEmpty, uid != "?" else { return false }
        guard uid == VirtualMic.uid || (uid == defaults.string(forKey: routedKey) && uid != defaults.string(forKey: key)) else {
            defaults.removeObject(forKey: routedKey); defaults.removeObject(forKey: key)
            return true // respect manual changes
        }
        let devices = (ids(sys, kAudioHardwarePropertyDevices) ?? []).filter {
            $0 != selected && ids($0, kAudioDevicePropertyDeviceIsAlive) == [1]
                && ids($0, kAudioDevicePropertyStreams, input)?.isEmpty == false
                && ids($0, kAudioDevicePropertyDeviceCanBeDefaultDevice, input) == [1]
        }
        let saved = defaults.string(forKey: key)
        let prior = devices.first { getName($0, kAudioDevicePropertyDeviceUID) == saved }
        let builtIn = devices.first { ids($0, kAudioDevicePropertyTransportType) == [kAudioDeviceTransportTypeBuiltIn] }
        guard let target = prior ?? builtIn, target != 0,
              let processes = ids(sys, kAudioHardwarePropertyProcessObjectList) else { return false }
        // Do not turn a silent virtual route into a live physical mic for a recorder.
        for p in processes {
            guard let running = ids(p, kAudioProcessPropertyIsRunningInput), running == [0] || running == [1] else { return false }
            if running == [1] {
                guard let inputs = ids(p, kAudioProcessPropertyDevices, input), !inputs.isEmpty else { return false }
                // Apply the same narrowly verified speaker-only exception as the live audio guard.
                if inputs.contains(0) {
                    guard ids(p, kAudioProcessPropertyIsRunningOutput) == [1],
                          let pid = ids(p, kAudioProcessPropertyPID), pid.count == 1, pid[0] > 0,
                          let outputs = ids(p, kAudioProcessPropertyDevices, kAudioObjectPropertyScopeOutput),
                          AudioGuard.speakerReference(pid: pid[0], bundle: getName(p, kAudioProcessPropertyBundleID),
                                                      inputs: inputs, outputs: outputs, device: selected) else { return false }
                    continue
                }
                guard !inputs.contains(selected) || settingsMeter(p) else { return false }
            }
        }
        guard currentInput == selected, selectInput(target) else { return false }
        guard currentInput == target else { return false }
        defaults.removeObject(forKey: routedKey); defaults.removeObject(forKey: key)
        return true
    }
}
