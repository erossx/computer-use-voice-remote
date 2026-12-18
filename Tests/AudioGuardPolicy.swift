import Foundation

@main struct AudioGuardPolicyTests {
    static func main() {
        typealias C = AudioGuard.Client
        let device: UInt32 = 123, own: UInt32 = 99
        let writer = C(pid: own, readerTrusted: false, reading: false, writing: true, inputs: [], outputs: [device])
        let reader = C(pid: 7, readerTrusted: true, reading: true, writing: false, inputs: [device], outputs: [])
        func result(_ clients: [C]?, requireWriter: Bool = true) -> AudioGuard.Verdict {
            AudioGuard.evaluate(clients, device: device, ownPID: own, requireWriter: requireWriter)
        }
        precondition(result(nil) == .unverifiable)
        precondition(result([]) == .unverifiable)
        precondition(result([], requireWriter: false) == .safe)
        precondition(result([writer, reader]) == .safe)
        // An additional device in the list cannot conceal virtual-mic access.
        let stranger = C(pid: 8, readerTrusted: false, reading: true, writing: false, inputs: [456, device], outputs: [])
        precondition(result([writer, reader, stranger]) == .unexpectedClient)
        let foreignWriter = C(pid: 8, readerTrusted: true, reading: false, writing: true, inputs: [], outputs: [device])
        precondition(result([writer, foreignWriter]) == .unexpectedClient)
        let unrelated = C(pid: 8, readerTrusted: false, reading: true, writing: true, inputs: [456], outputs: [789])
        precondition(result([writer, reader, unrelated]) == .safe)
        let ownAirPods = C(pid: own, readerTrusted: false, reading: true, writing: true, inputs: [456], outputs: [device])
        precondition(result([ownAirPods, reader]) == .safe)
        precondition(AudioGuard.evaluate([], device: 0, ownPID: own, requireWriter: false) == .unverifiable)
        precondition(AudioGuard.evaluate([], device: device, ownPID: 0, requireWriter: false) == .unverifiable)
        for route: [UInt32] in [[0], [device, 0], [0, device], [456, 0], [456, device, 0]] {
            precondition(!AudioGuard.speakerReference(pid: own, bundle: "com.apple.CoreSpeech",
                         inputs: route, outputs: [456], device: device))
        }
        for malformed in [
            C(pid: 0, readerTrusted: true, reading: true, writing: false, inputs: [device], outputs: []),
            C(pid: 7, readerTrusted: true, reading: true, writing: false, inputs: [], outputs: []),
            C(pid: own, readerTrusted: false, reading: false, writing: true, inputs: [], outputs: [0, device])
        ] {
            precondition(result([writer, malformed]) == .unverifiable)
        }
        var observations = 0
        precondition(AudioGuard.recheck { observations += 1; return observations == 3 ? .safe : .unverifiable } == .safe)
        precondition(observations == 3)
        observations = 0
        precondition(AudioGuard.recheck { observations += 1; return .unexpectedClient } == .unexpectedClient)
        precondition(observations == 1)
        precondition(AudioGuard.recheck { .unverifiable } == .unverifiable)
        print("PASS audio client policy: readers, writers, missing observations, unrelated devices, AirPods")
    }
}
