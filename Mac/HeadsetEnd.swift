import AVFAudio
import Foundation

/// During hands-free recording the AirPods stem can send CHUP instead of
/// a Now Playing command. Observe only that event, never use it to start audio.
final class HeadsetEnd {
    private var task:Process?
    private var pipe:Pipe?
    private var generation = UUID()
    var ended:()->Void = {}
    var unavailable:()->Void = {}
    // Register once, after initializing AVAudioApplication. Removing the
    // observer between calls can also remove the app's mute opt-in.
    private let audio = AVAudioApplication.shared
    private var observer: NSObjectProtocol?
    init() {
        observer = NotificationCenter.default.addObserver(
            forName: AVAudioApplication.inputMuteStateChangeNotification,
            object: nil, queue: .main
        ) { [weak self] notification in
            guard let self, self.task != nil,
                  (notification.userInfo?[AVAudioApplication.muteStateKey] as? NSNumber)?.boolValue == true,
                  self.audio.isInputMuted else { return }
            self.ended()
        }
    }

    func start(_ source:AirInput) {
        stop()
        let id = generation
        do {
            try audio.setInputMuteStateChangeHandler { [weak self] muted in
                if muted {
                    source.mute()
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.generation == id else { return }
                        self.ended()
                    }
                }
                return true
            }
            // Clear stored per-app mute before opening the mic on explicit start.
            try audio.setInputMuted(false)
        } catch {
            try? audio.setInputMuteStateChangeHandler(nil)
            stop()
            unavailable()
            return
        }
        let child = Process(), events = Pipe()
        child.executableURL=URL(fileURLWithPath:"/usr/bin/log")
        child.arguments=["stream","--style","compact","--predicate",
            "process == 'bluetoothd' AND category == 'Server.Handsfree' AND eventMessage CONTAINS 'Received call hangup event (AT+CHUP)'"]
        child.standardOutput=events
        child.standardError=FileHandle.nullDevice
        child.standardInput=FileHandle.nullDevice
        events.fileHandleForReading.readabilityHandler={ [weak self] handle in
            let data=handle.availableData
            if data.isEmpty {handle.readabilityHandler=nil;return}
            // Match a live event line, never the predicate printed at startup.
            guard String(decoding:data,as:UTF8.self).split(separator:"\n").contains(where:{
                $0.first?.isNumber == true && $0.contains("bluetoothd[") && $0.contains("AT+CHUP")
            }) else {return}
            DispatchQueue.main.async { [weak self] in
                guard let self,self.generation == id else {return}
                self.ended()
            }
        }
        child.terminationHandler={ [weak self] _ in DispatchQueue.main.async { [weak self] in
            guard let self,self.generation == id else {return}
            self.unavailable()
        }}
        task=child;pipe=events
        do {try child.run()} catch {stop();unavailable()}
    }
    func stop() {
        generation = UUID()
        // The owner has already stopped AirInput. Keep the handler installed
        // until the mute state has been cleared, including at the next start.
        if task != nil {
            try? audio.setInputMuted(false)
            try? audio.setInputMuteStateChangeHandler(nil)
        }
        pipe?.fileHandleForReading.readabilityHandler=nil
        if let task,task.isRunning {task.terminate()}
        task=nil;pipe=nil
    }
    deinit {
        stop()
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }
}
