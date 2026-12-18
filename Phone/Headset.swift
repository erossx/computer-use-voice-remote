import AVFoundation
import UIKit

final class Headset {
    private let buttons = MediaButtons()
    private var observers: [NSObjectProtocol] = []
    private(set) var enabled = false
    private(set) var uid: String?
    private var outputID: String?
    var press: ()->Void = {}
    var lost: ()->Void = {}
    var mute: ()->Void = {}
    private let session = AVAudioSession.sharedInstance()
    static func pods(_ port:AVAudioSessionPortDescription) -> Bool {
        let name = port.portName.lowercased()
        return [.bluetoothA2DP,.bluetoothHFP,.bluetoothLE].contains(port.portType)
            && (name.contains("airpods") || name.contains("에어팟"))
    }
    static var highQualityActive: Bool {
        guard #available(iOS 26.0, *),
              let port = AVAudioSession.sharedInstance().currentRoute.inputs.first,
              pods(port) else { return false }
        return port.bluetoothMicrophoneExtension?.highQualityRecording.isEnabled == true
    }
    var current:Bool {
        guard let out=session.currentRoute.outputs.first,Self.pods(out), out.uid == outputID,
              let mic=session.currentRoute.inputs.first,Self.pods(mic),mic.uid == uid else {return false}
        return true
    }
    enum Failure:Error {case unavailable}
    func arm() throws {
        guard !enabled else {return}
        guard let output=session.currentRoute.outputs.first,Self.pods(output) else {throw Failure.unavailable}
        do {
            var options: AVAudioSession.CategoryOptions = []
            if #available(iOS 26.0, *) {
                options = [.bluetoothHighQualityRecording,.allowBluetoothHFP]
            } else {options = [.allowBluetoothHFP]}
            try session.setCategory(.playAndRecord,mode:.default,options:options)
            // Do not require the preferred rate on Bluetooth routes using HFP.
            try? session.setPreferredSampleRate(48_000)
            try session.setAllowHapticsAndSystemSoundsDuringRecording(true)
            try session.setActive(true)
            let pods = session.availableInputs?.filter(Self.pods) ?? []
            guard pods.count == 1,let input=pods.first else {throw Failure.unavailable}
            try session.setPreferredInput(input)
            uid=input.uid
            enabled=true
            buttons.onPress = { [weak self] in
                guard let self,self.enabled,self.current,UIApplication.shared.applicationState == .active else {return}
                self.press()
            }
        } catch {disable();throw error}
    }
    func confirm() throws {
        guard enabled else {throw Failure.unavailable}
        outputID=session.currentRoute.outputs.first?.uid
        guard current else {disable();throw Failure.unavailable}
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName:AVAudioSession.routeChangeNotification,object:nil,queue:.main){[weak self] _ in
            guard let self,self.enabled,!self.current else{return}
            self.lost()
        })
        observers.append(center.addObserver(forName:AVAudioSession.interruptionNotification,object:nil,queue:.main){[weak self] n in
            if n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue {self?.lost()}
        })
        observers.append(center.addObserver(forName:AVAudioApplication.inputMuteStateChangeNotification,object:nil,queue:.main){[weak self] n in
            guard let self,self.enabled,(n.userInfo?[AVAudioApplication.muteStateKey] as? NSNumber)?.boolValue == true else{return}
            self.mute()
        })
        buttons.enable()
    }
    func listening(_ live:Bool) {buttons.setListening(live)}
    func disable() {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        enabled=false
        buttons.disable()
        uid=nil;outputID=nil
        try? session.setPreferredInput(nil)
        try? session.setActive(false,options:.notifyOthersOnDeactivation)
    }
}
