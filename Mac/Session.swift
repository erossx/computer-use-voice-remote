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
    var diagnostics: String { direct ? "nativeAirPods" : sink.diagnostics }
    var outputGaps: Int { sink.outputGaps }
    func consumePeak() -> Float { direct ? airInput.consumePeak() : sink.consumePeak() }
    private var device: UInt32 = 0
    private let recovery = InputRecovery()
    private var pendingRecovery = true
    private var restoredHeadset: UInt32?
    private var nextRecovery = 0.0
    private var recoveryNotice = false
    private var captureSince: Double?
    private var lastAudio = 0.0
    private var requested = false, stopTask = false
    private var since = 0.0, lastBeat = 0.0, lastAttempt = 0.0
    var report: (String)->Void = { _ in }
    private var quiet = SilenceTimeout()
    func changeDuration(_ seconds: Int) {
        if direct && phase == .live { quiet.changeDuration(seconds) }
    }
    private let clock: () -> Double
    init(clock: @escaping () -> Double = { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }) {
        self.clock = clock
    }
    private var now: Double { clock() }
    private func transition(_ state: Phase) {
        phase = state
        since = now
    }
    func receive(_ data: Data) {
        guard !direct else { return }
        if data.first == 0 || data.first == 1 {
            if phase == .live && data.count >= 3 && data.count <= 16385 && data.count % 2 == 1 && currentInput == device && privacyCheck(requireWriter: true) {
                lastAudio = now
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
        device = local ?? virtualMicID
        guard device != 0 else { return report("Mac의 ‘가상 마이크’에서 Airo Mic을 설치하거나 확인하세요") }
        let previous = currentInput
        guard previous != 0, (local != nil || ids(device,kAudioDevicePropertyDeviceIsRunningSomewhere)==[0]),
              let defaultOutput = ids(sys,kAudioHardwarePropertyDefaultOutputDevice)?.first,
              let systemOutput = ids(sys,kAudioHardwarePropertyDefaultSystemOutputDevice)?.first,
              defaultOutput != 0, systemOutput != 0,
              local != nil || (defaultOutput != device && systemOutput != device) else {
            return report("가상 마이크 설정과 다른 앱의 마이크 사용 여부를 확인하세요")
        }
        guard privacyCheck(requireWriter: false) else { return }
        guard currentInput == previous else {sink.stop();return report("입력 전환 실패")}
        recovery.remember(previous, routedTo:local)
        pendingRecovery = true
        guard previous == device || selectInput(device) else { sink.stop();return report("입력 전환 실패") }
        // Prime the virtual output with silence before ScreenCaptureKit opens its
        // reader. A late writer can lose part of every HAL buffer. Network PCM
        // stays gated until the reader and writer both pass the live checks.
        if local == nil {
            do { try sink.start(device:device) } catch {
                pendingRecovery = !recovery.restore()
                return report("오디오 준비 실패 · " + error.localizedDescription)
            }
        }
        direct = local != nil
        requested = false
        lastBeat = now
        transition(.routing)
        report("준비 중")
    }
    func stop() {
        guard phase != .idle && phase != .stopping else {return}
        if direct {airInput.stop()}
        sink.silence()
        transition(.stopping)
        report("종료 확인 중")
        lastAttempt = 0
        if stopTask && requested && press(["Stop Skydive"]) {stopTask = false}
        tick()
    }
    func tick() {
        if phase == .idle {
            // macOS can choose the idle virtual device when Bluetooth disconnects.
            // Preserve a manual switch while the restored headset is still present.
            if let prior = restoredHeadset, currentInput != prior {
                if currentInput != 0 {
                    if currentInput == virtualMicID, ids(prior, kAudioDevicePropertyDeviceIsAlive) != [1] {
                        pendingRecovery = true
                    }
                    restoredHeadset = nil
                }
            }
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
            guard privacyCheck(requireWriter: !direct && phase != .routing) else { return }
            if direct && (currentInput != device || airPodsInput() != headset || (phase == .live && elapsed > 300)) {return cancelDirect()}
            if !direct && (now-lastBeat > 2.5 || (phase == .live && elapsed > 300)) {return stop()}
        }
        switch phase {
        case .routing:
            if elapsed < (direct ? 0.8 : 0.5) {return}
            guard currentInput == device, !capturing(device) else {return stop()}
            guard privacyCheck(requireWriter: !direct) else {return}
            requested = true
            captureSince = nil
            transition(.starting)
            _ = press(["Start Voice"])
        case .starting:
            if currentInput != device || elapsed > 12 {return stop()}
            guard capturing(device), menuItems().map(name).contains("Stop Voice") else {
                captureSince = nil
                return
            }
            // Opening a reader precedes speech readiness. Keep the remote mic
            // closed during startup and restart this wait if capture disappears.
            if !direct {
                if captureSince == nil { captureSince = now }
                guard let start = captureSince, now - start >= 4 else { return }
                lastAudio = now
            }
            if direct, let headset {
                // Skydive captures AirPods directly. Airo only measures silence.
                do { try airInput.start(device:headset) }
                catch {
                    stop()
                    report("AirPods 입력을 열 수 없습니다 · " + error.localizedDescription)
                    return
                }
            }
            guard currentInput == device, capturing(device) else { return stop() }
            guard privacyCheck(requireWriter: !direct) else { return }
            transition(.live)
            if direct { quiet.start(now: since) }
            report("듣는 중")
        case .live:
            // Heartbeats can continue even when a remote audio tap has stalled.
            if !direct && now - lastAudio >= 3 {
                stopTask = true
                stop()
                report("마이크를 열 수 없습니다")
                return
            }
            if direct {
                if let t = airInput.lastSoundTime(), t >= since { quiet.heardSound(now: t) }
                if quiet.expired(now: now) { return cancelDirect() }
            }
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
                // Releasing the writer before replayd leaves the next session silent.
                sink.stop()
                let restored = recovery.restore()
                pendingRecovery = !restored || currentInput == virtualMicID
                restoredHeadset = direct && currentInput == device ? device : nil
                if pendingRecovery && elapsed < 5 { return }
                if stopTask { press(["Stop Skydive"]);stopTask = false }
                direct = false
                transition(.idle)
                recoveryNotice = pendingRecovery
                report(pendingRecovery ? "Mac 사운드 설정에서 입력을 복원하세요" : "대기 중")
            } else if elapsed > 5 {sink.stop();report("Mac에서 Skydive 음소거를 확인하세요")}
        case .idle: break
        }
    }
}
