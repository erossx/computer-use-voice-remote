// Isolated Session harness: never calls HAL, Skydive, or microphone APIs.
import Foundation
import CoreAudio

var macSessionUnlocked = true
let sys: UInt32 = 1
let diveID = "com.example.no-running-app"
var currentInput: UInt32 = 10
var virtualMicID: UInt32 = 123
var captured = false
var actions: [String] = []
func airPodsInput() -> UInt32? { 456 }
func canControlSkydive() -> Bool { true }
func menuItems() -> [String] { captured ? ["Stop Voice"] : ["Start Voice"] }
func name(_ value: String) -> String { value }
func activeInputs() -> [UInt32]? { captured ? [123] : [] }
func capturing(_ device: UInt32) -> Bool { captured }
@discardableResult func press(_ names: [String]) -> Bool { actions += names; return true }
func selectInput(_ device: UInt32) -> Bool { currentInput = device; return true }
let input = kAudioObjectPropertyScopeInput
enum VirtualMic { static let uid = "airo" }
var present: [UInt32] = [10, 11, 123]
var otherReader = false
var speakerOnly = false
var verifiedSpeaker = false
func getName(_ id: UInt32, _ key: AudioObjectPropertySelector) -> String { id == 123 ? "airo" : "mic-\(id)" }
func ids(_ object: UInt32, _ key: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [UInt32]? {
    switch key {
    case kAudioHardwarePropertyDevices: return present
    case kAudioDevicePropertyTransportType: return object == 10 ? [kAudioDeviceTransportTypeBuiltIn] : [kAudioDeviceTransportTypeBluetooth]
    case kAudioHardwarePropertyProcessObjectList: return [88]
    case kAudioProcessPropertyIsRunningInput: return [otherReader ? 1 : 0]
    case kAudioProcessPropertyDevices:
        if speakerOnly { return scope == input ? [22,0] : [22] }
        return [123]
    case kAudioDevicePropertyDeviceIsRunningSomewhere: return [0]
    case kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultSystemOutputDevice: return [22]
    default: return [1]
    }
}
final class Sink {
    let outputGaps = 0
    func consumePeak()->Float {0}
    static var starts = 0, pushes = 0, stops = 0
    func start(device: UInt32) throws { Self.starts += 1 }
    func stop() { Self.stops += 1 }
    static var nativePackets = 0
    func push48(_ data:Data) { Self.nativePackets += 1 }
    func push(_ data: Data) { Self.pushes += 1 }
}
final class AirInput {
    static var starts = 0, stops = 0
    func start(device: UInt32, sink: Sink) throws { precondition(device == 456); Self.starts += 1 }
    func stop() { Self.stops += 1 }
}
enum AudioGuard {
    static func speakerReference(pid: UInt32, bundle: String, inputs: [UInt32], outputs: [UInt32], device: UInt32) -> Bool {
        verifiedSpeaker && inputs == [22,0] && outputs == [22] && device == 123
    }
    enum Verdict { case safe, unexpectedClient, unverifiable
        var message: String { "privacy stop" }
    }
    static var verdict = Verdict.safe
    static func check(device: UInt32, requireWriter: Bool) -> Verdict { verdict }
}
@main struct SessionPrivacyTests {
    static func main() {
        let suite=UUID().uuidString
        let prefs=UserDefaults(suiteName:suite)!
        defer { prefs.removePersistentDomain(forName:suite) }
        let recovery=InputRecovery(defaults:prefs)
        currentInput=123
        precondition(recovery.restore() && currentInput==10)
        recovery.remember(11)
        currentInput=123
        precondition(InputRecovery(defaults:prefs).restore() && currentInput==11)
        recovery.remember(11)
        present=[10,123]
        currentInput=123
        otherReader=true
        precondition(!recovery.restore() && currentInput==123)
        speakerOnly=true
        precondition(!recovery.restore() && currentInput==123)
        verifiedSpeaker=true
        precondition(recovery.restore() && currentInput==10)
        speakerOnly=false
        verifiedSpeaker=false
        currentInput=123
        otherReader=false
        precondition(recovery.restore() && currentInput==10)
        present=[10,11,123]
        recovery.remember(10)
        currentInput=11
        precondition(recovery.restore() && currentInput==11)
        currentInput=123
        let stale=Session()
        stale.tick()
        precondition(currentInput==10)
        print("PASS input recovery: startup, saved UID, disconnected input, recording guard, manual changes")
        let locked = Session()
        locked.screenUnlocked = false
        locked.receive(Data("on".utf8))
        precondition(locked.phase == .idle && Sink.starts == 0)
        locked.screenUnlocked = true
        macSessionUnlocked = false
        locked.receive(Data("on".utf8))
        precondition(locked.phase == .idle && Sink.starts == 0)
        macSessionUnlocked = true
        AudioGuard.verdict = .unverifiable
        locked.receive(Data("on".utf8))
        precondition(locked.phase == .idle && Sink.starts == 0)
        AudioGuard.verdict = .safe
        let phone = Session()
        phone.receive(Data("on".utf8))
        precondition(phone.phase == .routing)
        Thread.sleep(forTimeInterval: 0.36)
        phone.tick()
        precondition(phone.phase == .starting && Sink.starts == 0)
        captured = true
        phone.tick()
        precondition(phone.phase == .live && Sink.starts == 1)
        phone.receive(Data([0,1,2]))
        precondition(Sink.pushes == 1)
        phone.receive(Data([1,1,2]))
        phone.receive(Data([1,1]))
        precondition(Sink.nativePackets == 1)
        AudioGuard.verdict = .unexpectedClient
        phone.receive(Data([0,1,2]))
        precondition(phone.phase == .stopping && Sink.pushes == 1 && Sink.stops > 0)
        captured = false
        currentInput = 10
        AudioGuard.verdict = .safe
        let direct = Session()
        direct.toggleDirect()
        precondition(direct.phase == .routing && direct.direct)
        Thread.sleep(forTimeInterval: 0.81)
        direct.tick()
        precondition(direct.phase == .starting && AirInput.starts == 1)
        direct.screenUnlocked = false
        precondition(direct.phase == .stopping && AirInput.stops == 1)
        // Polling covers missed console notifications in addition to the setter.
        currentInput = 10
        let missed = Session()
        missed.receive(Data("on".utf8))
        macSessionUnlocked = false
        missed.tick()
        precondition(missed.phase == .stopping)
        print("PASS virtual output opens only after capture starts")
        print("PASS session privacy: locked starts, unknown state, live foreign client, direct AirPods, missed lock event")
    }
}
