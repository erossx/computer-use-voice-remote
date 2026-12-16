import CoreAudio
import Foundation
import Security

/// Core Audio's numeric IDs can be reused after a Bluetooth reconnect or restart.
struct InputRecovery {
    private let defaults: UserDefaults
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

    func remember(_ id: UInt32) {
        guard id != 0 else { return }
        let uid = getName(id, kAudioDevicePropertyDeviceUID)
        guard uid != VirtualMic.uid, !uid.isEmpty, uid != "?" else { return }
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
        guard uid == VirtualMic.uid else {
            defaults.removeObject(forKey: key)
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
                guard let inputs = ids(p, kAudioProcessPropertyDevices, input), !inputs.isEmpty,
                      !inputs.contains(0), !inputs.contains(selected) || settingsMeter(p) else { return false }
            }
        }
        guard currentInput == selected, selectInput(target) else { return false }
        guard currentInput == target else { return false }
        defaults.removeObject(forKey: key)
        return true
    }
}
