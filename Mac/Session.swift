import Cocoa
import CoreAudio

final class Session {
    enum Phase { case idle, routing, starting, live, stopping }
    private(set) var phase = Phase.idle
    var screenUnlocked = macSessionUnlocked {
        didSet { if !screenUnlocked { stop() } }
    }
    private func privacyCheck(requireWriter: Bool) -> Bool {
        guard screenUnlocked && macSessionUnlocked else {
            stop()
            report("Mac 잠금을 해제한 뒤 다시 시작하세요")
            return false
        }
        let verdict = AudioGuard.check(device: device, requireWriter: requireWriter)
        guard verdict == .safe else {
            stop()
            report(verdict.message)
            return false
        }
        return true
    }
    private(set) var direct = false
    private var headset:UInt32?
    func toggleDirect() {
        if direct { cancelDirect(); return }
        guard phase == .idle, let route = airPodsInput() else {return}
        headset = route
        begin(local:route)
    }
    func cancelDirect() {
        guard direct else {return}
        stopTask = requested
        stop()
    }
    let airInput = AirInput()
    private let sink = Sink()
    var outputGaps: Int { sink.outputGaps }
    func consumePeak() -> Float { sink.consumePeak() }
    private var device: UInt32 = 0
    private let recovery = InputRecovery()
    private var pendingRecovery = true
    private var nextRecovery = 0.0
    private var recoveryNotice = false
    private var requested = false, stopTask = false
    private var since = 0.0, lastBeat = 0.0, lastAttempt = 0.0
    var report: (String)->Void = { _ in }
    private var now: Double { ProcessInfo.processInfo.systemUptime }
    private func transition(_ state: Phase) {
        phase = state
        since = now
    }
    func receive(_ data: Data) {
        guard !direct else { return }
        if data.first == 0 || data.first == 1 {
            if phase == .live && data.count % 2 == 1 && currentInput == device && privacyCheck(requireWriter: true) {
                if data.first == 1 { sink.push48(Data(data.dropFirst())) }
                else { sink.push(Data(data.dropFirst())) }
            }
            return
        }
        switch String(decoding:data,as:UTF8.self) {
        case "ping": lastBeat = now
        case "on": begin()
        case "off": stop()
        case "cancel":
            if phase == .idle { _ = press(["Stop Skydive"]) }
            else { stopTask = true; stop() }
        default: break
        }
    }
    private func begin(local:UInt32? = nil) {
        guard phase == .idle else {return}
        guard screenUnlocked && macSessionUnlocked else { return report("Mac 잠금을 해제한 뒤 다시 시작하세요") }
        guard canControlSkydive() else {return report("Mac의 Airo에서 Skydive 제어를 허용하세요")}
        guard menuItems().map(name).contains("Start Voice"),activeInputs()==[] else {
            return report("Skydive를 열고 음성 모드를 먼저 꺼주세요")
        }
        device = virtualMicID
        guard device != 0 else { return report("Mac의 ‘가상 마이크’에서 Airo Mic을 설치하거나 확인하세요") }
        let previous = currentInput
        guard previous != 0, ids(device,kAudioDevicePropertyDeviceIsRunningSomewhere)==[0],
              let defaultOutput = ids(sys,kAudioHardwarePropertyDefaultOutputDevice)?.first,
              let systemOutput = ids(sys,kAudioHardwarePropertyDefaultSystemOutputDevice)?.first,
              defaultOutput != 0, systemOutput != 0,
              defaultOutput != device, systemOutput != device else {
            return report("가상 마이크 설정과 다른 앱의 마이크 사용 여부를 확인하세요")
        }
        guard privacyCheck(requireWriter: false) else { return }
        guard currentInput == previous else {sink.stop();return report("입력 전환 실패")}
        recovery.remember(previous)
        pendingRecovery = true
        guard selectInput(device) else { sink.stop();return report("입력 전환 실패") }
        direct = local != nil
        requested = false
        lastBeat = now
        transition(.routing)
        report("준비 중")
    }
    func stop() {
        guard phase != .idle && phase != .stopping else {return}
        if direct {airInput.stop()}
        sink.stop()
        transition(.stopping)
        report("종료 확인 중")
        lastAttempt = 0
        if stopTask && requested && press(["Stop Skydive"]) {stopTask = false}
        tick()
    }
    func tick() {
        if phase == .idle {
            if pendingRecovery && screenUnlocked && macSessionUnlocked && now >= nextRecovery {
                nextRecovery = now + 2
                pendingRecovery = !recovery.restore()
                if pendingRecovery && !recoveryNotice { report("Mac 사운드 설정에서 입력을 복원하세요") }
                if !pendingRecovery && recoveryNotice { report("대기 중") }
                recoveryNotice = pendingRecovery
            }
            return
        }
        let elapsed = now - since
        if phase != .stopping {
            guard privacyCheck(requireWriter: phase == .live) else { return }
            if direct && (airPodsInput() != headset || (phase == .live && elapsed > 300)) {return cancelDirect()}
            if !direct && (now-lastBeat > 2.5 || (phase == .live && elapsed > 300)) {return stop()}
        }
        switch phase {
        case .routing:
            if elapsed < (direct ? 0.8 : 0.35) {return}
            guard currentInput == device, !capturing(device) else {return stop()}
            if direct, let headset {
                do { try airInput.start(device:headset,sink:sink) }
                catch {
                    stop()
                    report("AirPods 입력을 열 수 없습니다 · " + error.localizedDescription)
                    return
                }
            }
            requested = true
            transition(.starting)
            _ = press(["Start Voice"])
        case .starting:
            if currentInput != device || elapsed > 12 {return stop()}
            if capturing(device),menuItems().map(name).contains("Stop Voice") {
                // With separate HAL clients a writer opened before replayd can
                // leave ScreenCaptureKit receiving silent frames. Start it only
                // after the verified reader has opened the virtual microphone.
                do { try sink.start(device:device) } catch {
                    stop()
                    report("오디오 준비 실패 · " + error.localizedDescription)
                    return
                }
                guard currentInput == device, capturing(device) else { return stop() }
                guard privacyCheck(requireWriter:true) else { return }
                transition(.live)
                report("듣는 중")
            }
        case .live:
            if currentInput != device || !capturing(device) || !menuItems().map(name).contains("Stop Voice") {stop()}
        case .stopping:
            let labels = menuItems().map(name)
            if requested && labels.contains("Stop Voice") && now-lastAttempt > 0.8 {
                lastAttempt = now
                press(["Stop Voice"])
            }
            let gone = NSRunningApplication.runningApplications(withBundleIdentifier:diveID).isEmpty
            if elapsed > (requested ? 1.2 : 0.4), !requested || ((gone || labels.contains("Start Voice")) && !capturing(device) && activeInputs()==[]) {
                if now-lastAttempt <= 0.4 { return }
                lastAttempt = now
                let restored = recovery.restore()
                pendingRecovery = !restored || currentInput == device
                if pendingRecovery && elapsed < 5 { return }
                if stopTask { press(["Stop Skydive"]);stopTask = false }
                direct = false
                transition(.idle)
                recoveryNotice = pendingRecovery
                report(pendingRecovery ? "Mac 사운드 설정에서 입력을 복원하세요" : "대기 중")
            } else if elapsed > 5 {report("Mac에서 Skydive 음소거를 확인하세요")}
        case .idle: break
        }
    }
}
