import CoreAudio
import Foundation

@main struct Route {
    static func main() throws {
        let chosen = virtualMicID
        guard chosen != 0 else {print("No registered microphone");exit(2)}
        precondition(getName(chosen,kAudioDevicePropertyDeviceUID) == "com.leeslab.skydiveRemote.mic")
        let sink = Sink()
        let outputID = ids(sys,kAudioHardwarePropertyDefaultOutputDevice)!.first!
        precondition(!VirtualMic.matches(outputID))
        do {
            try sink.start(device:outputID)
            sink.stop()
            fatalError("Unexpected routing to physical output")
        } catch { print("PASS non-virtual output rejected") }
        precondition(virtualMicID == chosen)
        print("PASS device discovery")
    }
}
