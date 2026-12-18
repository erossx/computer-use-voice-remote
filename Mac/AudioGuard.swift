import Foundation
import CoreAudio
import Security

/// HAL observation is a fail-closed tripwire, not exclusive device ownership.
/// Another process can attach between observations; driver admission would be
/// necessary to guarantee that no sample ever reaches another consumer.
enum AudioGuard {
    enum Verdict: Equatable {
        case safe, unexpectedClient, unverifiable
        var message: String {
            switch self {
            case .safe: return ""
            case .unexpectedClient: return "다른 앱이 가상 마이크를 사용 중입니다"
            case .unverifiable: return "가상 마이크 사용 상태를 확인할 수 없습니다"
            }
        }
    }
    struct Client {
        let pid: UInt32
        let readerTrusted: Bool
        let reading: Bool
        let writing: Bool
        let inputs: [UInt32]
        let outputs: [UInt32]
    }

    static func evaluate(_ clients: [Client]?, device: UInt32, ownPID: UInt32,
                         requireWriter: Bool) -> Verdict {
        guard device != 0, ownPID != 0, let clients else { return .unverifiable }
        var writerFound = false
        for c in clients {
            guard c.pid != 0,
                  !c.reading || (!c.inputs.isEmpty && !c.inputs.contains(0)),
                  !c.writing || (!c.outputs.isEmpty && !c.outputs.contains(0)) else {
                return .unverifiable
            }
            // Only this exact bridge process may feed PCM into the device.
            if c.writing && c.outputs.contains(device) {
                guard c.pid == ownPID else { return .unexpectedClient }
                writerFound = true
            }
            if c.reading && c.inputs.contains(device) {
                guard c.pid == ownPID || c.readerTrusted else { return .unexpectedClient }
            }
        }
        return requireWriter && !writerFound ? .unverifiable : .safe
    }

    private static func trustedReader(pid: UInt32, bundle: String) -> Bool {
        let requirement: String
        switch bundle {
        case diveID:
            // Team identity verified against the locally installed official app.
            requirement = "anchor apple generic and identifier \"com.openai.sky.dive\" and certificate leaf[subject.OU] = \"2DC432GLL2\""
        case "com.apple.replayd":
            requirement = "anchor apple and identifier \"com.apple.replayd\""
        default: return false
        }
        return validates(pid, requirement)
    }

    private static func validates(_ pid: UInt32, _ requirement: String) -> Bool {
        var code: SecCode?
        var rule: SecRequirement?
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: NSNumber(value: pid)] as CFDictionary,
                                            [], &code) == errSecSuccess,
              let code,
              SecRequirementCreateWithString(requirement as CFString, [], &rule) == errSecSuccess,
              let rule else { return false }
        return SecCodeCheckValidity(code, [], rule) == errSecSuccess
    }

    // During the start/stop sound, corespeechd reports [speaker, unknown]
    // as inputs. Only accept this exact, signed, output-only speaker route.
    static func speakerReference(pid: UInt32, bundle: String, inputs: [UInt32],
                                 outputs: [UInt32], device: UInt32) -> Bool {
        guard bundle == "com.apple.CoreSpeech", inputs.count == 2, inputs[1] == 0,
              inputs[0] != 0, inputs[0] != device, outputs == [inputs[0]],
              ids(inputs[0], kAudioDevicePropertyTransportType) == [kAudioDeviceTransportTypeBuiltIn],
              ids(inputs[0], kAudioDevicePropertyStreams, input) == [],
              ids(inputs[0], kAudioDevicePropertyStreams, output)?.isEmpty == false else { return false }
        return validates(pid, "anchor apple and identifier \"com.apple.corespeechd\"")
    }

    static func check(device: UInt32, requireWriter: Bool) -> Verdict {
        // Core Audio can change its process list while taking a snapshot.
        // Recheck synchronously, without passing audio through during the retry.
        recheck { snapshot(device: device, requireWriter: requireWriter) }
    }

    // HAL may publish an object before all of its properties are readable.
    // No packet is accepted on an incomplete observation. Never retry a known
    // unauthorized client. This runs on the control queue, not the render thread.
    static func recheck(_ read: () -> Verdict) -> Verdict {
        for delay in [0.0, 0.002, 0.005, 0.010] {
            if delay > 0 { Thread.sleep(forTimeInterval: delay) }
            let result = read()
            if result != .unverifiable { return result }
        }
        return .unverifiable
    }

    private static func snapshot(device: UInt32, requireWriter: Bool) -> Verdict {
        guard let processes = ids(sys, kAudioHardwarePropertyProcessObjectList) else { return .unverifiable }
        var clients: [Client] = []
        for process in processes {
            guard let pid = ids(process, kAudioProcessPropertyPID), pid.count == 1, pid[0] > 0,
                  let reading = ids(process, kAudioProcessPropertyIsRunningInput), reading.count == 1, reading[0] <= 1,
                  let writing = ids(process, kAudioProcessPropertyIsRunningOutput), writing.count == 1, writing[0] <= 1 else {
                return .unverifiable
            }
            // Do not require inactive processes to expose unused direction lists.
            let inputs = reading[0] == 1 ? ids(process, kAudioProcessPropertyDevices, input) : []
            let outputs = writing[0] == 1 ? ids(process, kAudioProcessPropertyDevices, output) : []
            guard let inputs, let outputs,
                  reading[0] == 0 || !inputs.isEmpty,
                  writing[0] == 0 || !outputs.isEmpty else { return .unverifiable }
            if inputs.contains(0), reading == [1], writing == [1],
               speakerReference(pid: pid[0], bundle: getName(process, kAudioProcessPropertyBundleID),
                                inputs: inputs, outputs: outputs, device: device) {
                continue
            }
            let trusted = inputs.contains(device) && trustedReader(pid: pid[0], bundle: getName(process, kAudioProcessPropertyBundleID))
            clients.append(Client(pid: pid[0], readerTrusted: trusted, reading: reading[0] == 1,
                                  writing: writing[0] == 1, inputs: inputs, outputs: outputs))
        }
        // A process-list change during enumeration is an unverifiable snapshot.
        guard let after = ids(sys, kAudioHardwarePropertyProcessObjectList), Set(after) == Set(processes) else {
            return .unverifiable
        }
        return evaluate(clients, device: device, ownPID: UInt32(ProcessInfo.processInfo.processIdentifier), requireWriter: requireWriter)
    }
}
