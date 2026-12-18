import AVFoundation
import SwiftUI
import CoreImage.CIFilterBuiltins

enum RemoteProfile: String, CaseIterable, Identifiable {
    case iphone, visionPro
    var id: String { rawValue }
    var title: String { self == .iphone ? "iPhone" : "Vision Pro" }
    var symbol: String { self == .iphone ? "iphone" : "visionpro" }
}

class Bridge: ObservableObject {
    let session = Session()
    private let channels: [RemoteProfile: Wire] = [.iphone: Wire(), .visionPro: Wire()]
    var wire: Wire { channels[profile]! }
    private var credentials: [RemoteProfile: String] = [:]
    private var heartbeat: [RemoteProfile: TimeInterval] = [:]
    private var retries: [RemoteProfile: DispatchWorkItem] = [:]
    @Published private(set) var online = Set<RemoteProfile>()
    var paired: Bool { online.contains(profile) }

    enum Source: Equatable {
        case airPods
        case remote(RemoteProfile)
        var title: String {
            switch self { case .airPods: return "AirPods"; case .remote(let p): return p.title }
        }
    }
    @Published private(set) var owner: Source?
    private var pending: Source?
    private var pendingUntil: TimeInterval = 0
    private var terminating = false

    private func send(_ text: String, to source: Source?) {
        if case let .remote(p) = source, online.contains(p) { channels[p]?.send(Data(text.utf8)) }
    }

    private func ready(_ source: Source) -> Bool {
        guard !terminating, unlocked, macSessionUnlocked else {return false}
        switch source {
        case .airPods: return armed && airPodsInput() != nil
        case .remote(let p): return online.contains(p) && now - (heartbeat[p] ?? 0) < 4
        }
    }

    private func request(_ source: Source) {
        guard ready(source) else {return}
        if session.phase != .idle {
            guard source != owner, source != pending else {return}
            // Only an explicit start may take over. Replacing a queued request
            // also releases the displaced remote's pending microphone UI.
            send("대기 중", to: pending)
            pending = source
            pendingUntil = now + 7
            send("준비 중", to: source)
            session.stop()
            return
        }
        owner = source
        if source == .airPods {session.toggleDirect()}
        else {session.receive(Data("on".utf8))}
        if session.phase == .idle { owner = nil }
    }

    private func removeSource(_ source: Source) {
        if pending == source { pending = nil }
        if owner == source { session.stop() }
    }

    private func advance() {
        guard let next = pending else {return}
        guard now < pendingUntil, ready(next) else {
            pending = nil
            send("대기 중", to: next)
            return
        }
        if session.phase == .idle {
            pending = nil
            request(next)
        }
    }

    func stopAll() {
        send("대기 중", to: pending)
        pending = nil
        if session.direct {session.cancelDirect()} else {session.stop()}
    }
    func shutdown() { terminating = true; pending = nil; session.stop() }

    private func receive(_ data: Data, from p: RemoteProfile) {
        let source = Source.remote(p)
        if data == Data("ping".utf8) {
            heartbeat[p] = now
            channels[p]?.send(Data("pong".utf8))
            if owner == source {session.receive(data)}
            return
        }
        if data == Data("on".utf8) {request(source);return}
        if data == Data("off".utf8) || data == Data("cancel".utf8) {
            if pending == source {
                pending = nil
                send("대기 중", to: source)
                return
            }
            if owner == nil && pending == nil && session.phase == .idle && data == Data("cancel".utf8) {
                session.receive(data)
                return
            }
        }
        guard owner == source, session.phase != .stopping else {return}
        session.receive(data)
    }
    let timeSetting = SilenceSync()
    private func syncRegisteredRemotes() {
        guard unlocked, macSessionUnlocked else { timeSetting.close(); return }
        for target in [RemoteProfile.iphone, .visionPro] {
            let source = target == .iphone ? PairStore() : PairStore(service: "kr.leeslab.VoiceRemote.pairing.visionPro")
            let record = try? source.load()
            timeSetting.configure(target.rawValue, key: record?.legacy == false ? record?.key : nil, host: true) { [weak self] in
                self?.unlocked == true && macSessionUnlocked
            }
        }
    }
    private let headsetEnd = HeadsetEnd()
    private let media = MediaButtons()
    @Published private(set) var armed = false
    @Published private(set) var airPodsRate: Double?
    var airPodsRecordingLabel: String? {
        guard armed, let rate = airPodsRate else {return nil}
        let mode = rate <= 24_000 ? localized("AirPods 표준 녹음") : "AirPods"
        return mode + " · " + (rate / 1000).formatted() + " kHz"
    }
    private func refreshAirPodsRate(_ device: AudioDeviceID?) {
        var rate: Double?
        if armed, let device, let stream = ids(device, kAudioDevicePropertyStreams, input)?.first {
            var address = property(kAudioStreamPropertyPhysicalFormat)
            var format = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout.size(ofValue: format))
            if AudioObjectGetPropertyData(stream, &address, 0, nil, &size, &format) == noErr,
               format.mSampleRate.isFinite, format.mSampleRate > 0 {
                rate = format.mSampleRate
            }
        }
        if airPodsRate != rate { airPodsRate = rate }
    }
    @Published private(set) var available = false
    @Published var presses = 0
    @Published var signals = 0
    func arm(_ enabled:Bool, manual: Bool = true) {
        if manual { UserDefaults.standard.set(enabled, forKey: "airPodsAutoReady") }
        if enabled && (!unlocked || !macSessionUnlocked) {return}
        if enabled, AVCaptureDevice.authorizationStatus(for:.audio) != .authorized {
            let epoch = profileEpoch
            AVCaptureDevice.requestAccess(for:.audio) { [weak self] ok in
                DispatchQueue.main.async {
                    guard let self, self.profileEpoch == epoch else {return}
                    if ok {self.arm(true)}
                    else {self.status="시스템 설정에서 Airo 마이크 접근을 허용하세요"}
                }
            }
            return
        }
        if enabled {
            guard airPodsInput() != nil else {return}
            armed = true
            media.enable()
        } else {
            armed = false
            media.disable()
            if pending == .airPods { pending = nil }
            if session.phase != .stopping { session.cancelDirect() }
        }
    }
    func localPress() {
        guard unlocked,armed,airPodsInput() != nil else {return}
        presses += 1
        if pending == .airPods {pending = nil;return}
        if owner == .airPods {session.cancelDirect();return}
        request(.airPods)
    }
    private let diagnosticLevels = CommandLine.arguments.contains("--airo-levels")
    @Published private(set) var peakDB = -96
    @Published var status = "대기 중"
    @Published var link = "연결 준비 중"
    @Published var trusted = canControlSkydive()
    @Published private(set) var profile = RemoteProfile(rawValue: UserDefaults.standard.string(forKey: "macRemoteProfile") ?? "") ?? .iphone
    private var store: PairStore {
        profile == .iphone ? PairStore() : PairStore(service: "kr.leeslab.VoiceRemote.pairing.visionPro")
    }
    var canSwitchProfile: Bool { unlocked && macSessionUnlocked && session.phase == .idle && !awaitingReceipt }
    private var profileEpoch = UUID()
    @Published private(set) var pairingCodeCopied = false
    private var clipboardChangeCount: Int?
    private var clipboardJob: DispatchWorkItem?

    func selectProfile(_ next: RemoteProfile) {
        guard next != profile, canSwitchProfile else { return }
        profileEpoch = UUID()
        if !registered { retries.removeValue(forKey: profile)?.cancel() }
        clearPairingClipboard()
        if !registered { wire.close() }
        profile = next
        UserDefaults.standard.set(next.rawValue, forKey: "macRemoteProfile")
        registered=false; migrating=false; phoneApproved=false
        credential=""; code=""; verification=""; expires=0; approvalDeadline=0
        awaitingReceipt=false; rotatesDiscovery=false; storeError=false; failures=0
        link="연결 준비 중"
        restore()
    }

    func copyPairingCode() {
        guard unlocked, macSessionUnlocked, session.phase == .idle, !registered,
              verification.isEmpty, now < expires, UUID(uuidString: code) != nil else { return }
        clearPairingClipboard()
        let board = NSPasteboard.general
        board.clearContents()
        guard board.setString(code, forType: .string) else { return }
        clipboardChangeCount = board.changeCount
        pairingCodeCopied = true
        let copiedAt = board.changeCount
        let job = DispatchWorkItem { [weak self] in
            guard let self, self.clipboardChangeCount == copiedAt else { return }
            self.clearPairingClipboard()
        }
        clipboardJob = job
        DispatchQueue.main.asyncAfter(deadline: .now()+90, execute: job)
    }

    private func clearPairingClipboard() {
        clipboardJob?.cancel(); clipboardJob=nil
        if let count=clipboardChangeCount, NSPasteboard.general.changeCount == count {
            NSPasteboard.general.clearContents()
        }
        clipboardChangeCount=nil
        pairingCodeCopied=false
    }
    @Published private(set) var code = ""
    @Published private(set) var registered = false
    @Published private(set) var verification = ""
    @Published private(set) var migrating = false
    @Published private(set) var unlocked = macSessionUnlocked
    // Old iPhones only discover the original service name. Opt in only after
    // receiving a capability on an authenticated, approved connection.
    private var discoveryPreference: String { discoveryKey(profile) }
    private func discoveryKey(_ target: RemoteProfile) -> String {
        target == .iphone ? "pairedPeerRotatingDiscoveryV1" : "pairedPeerRotatingDiscoveryV1.visionPro"
    }
    private(set) var rotatesDiscovery = false
    private var credential = ""
    private var expires: TimeInterval = 0
    private var approvalDeadline: TimeInterval = 0
    @Published private(set) var phoneApproved=false
    private var awaitingReceipt = false
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    private var suspended = false
    private var observations: [(NotificationCenter,NSObjectProtocol)] = []
    @Published var storeError = false
    private var failures = 0
    var timer: Timer?
    init() {
        timeSetting.changed = { [weak self] in self?.session.changeDuration($0) }
        headsetEnd.ended = { [weak self] in
            guard let self,self.armed,self.session.direct,self.session.phase != .stopping else {return}
            self.signals += 1
            self.presses += 1
            self.session.cancelDirect()
        }
        headsetEnd.unavailable = { [weak self] in
            guard let self,self.session.direct else {return}
            self.session.cancelDirect()
            self.status = "종료 신호를 확인할 수 없습니다"
        }
        media.onSignal = { [weak self] in self?.signals += 1 }
        media.onPress = { [weak self] in self?.localPress() }
        session.report = { [weak self] text in
            self?.status = text
            guard let self else {return}
            if self.session.direct && self.session.phase == .routing {self.headsetEnd.start(self.session.airInput)}
            if self.session.phase == .stopping || self.session.phase == .idle {self.headsetEnd.stop()}
            self.media.setListening(self.session.direct && self.session.phase == .live)
            self.send(text, to: self.owner)
            if self.session.phase == .idle {
                self.owner = nil
                if text != "대기 중" {
                    self.send(text, to: self.pending)
                    self.pending = nil
                }
            }
        }
        for (target, channel) in channels {bind(channel, to: target)}
        observePrivacy()
        if unlocked { restore() } else {link="Mac 잠금을 해제한 뒤 다시 시작하세요"}
        timer = Timer(timeInterval:0.2,repeats:true) { [weak self] _ in
            guard let self else {return}
            updateLock()
            if unlocked && !registered && expires > 0 && (now >= expires || (!verification.isEmpty && now >= approvalDeadline)) {
                reset()
            }
            if awaitingReceipt && now >= approvalDeadline {
                awaitingReceipt = false
                host(profile, key:credential)
            }
            let route = airPodsInput()
            refreshAirPodsRate(route)
            let ready = route != nil
            if available != ready {available = ready}
            if !ready && armed {arm(false, manual:false)}
            if ready && unlocked && !armed && !terminating &&
                UserDefaults.standard.object(forKey: "airPodsAutoReady") as? Bool != false &&
                AVCaptureDevice.authorizationStatus(for:.audio) == .authorized {arm(true, manual:false)}
            session.tick()
            let level = session.phase == .live ? Int(20 * log10(max(0.000016,session.consumePeak()))) : -96
            if diagnosticLevels && session.phase == .live {
                NSLog("Airo signal dBFS %d %@", level, session.diagnostics)
            }
            if peakDB != level { peakDB = level }
            for target in Array(online) where now - (heartbeat[target] ?? 0) > 4 {
                channels[target]?.close()
                retry(target)
            }
            advance()
            let next = canControlSkydive()
            if trusted != next {trusted = next}
        }
        RunLoop.main.add(timer!,forMode:.common)
    }
    private func bind(_ channel: Wire, to target: RemoteProfile) {
        channel.onMessage = { [weak self] data in
            guard let self, unlocked, macSessionUnlocked else { return }
            if target == profile {
                if !verification.isEmpty && data == Data("confirm".utf8) {phoneApproved=true;return}
                if awaitingReceipt && data == Data("stored".utf8) {
                    awaitingReceipt = false
                    credentials[target] = credential
                    markOnline(target)
                    syncRegisteredRemotes()
                    return
                }
            }
            guard online.contains(target) else {return}
            if data == Data("discovery-rotation-v1".utf8) {
                UserDefaults.standard.set(true, forKey: discoveryKey(target))
                if target == profile { rotatesDiscovery = true }
                return
            }
            receive(data, from: target)
        }
        channel.onConnected = { [weak self, weak channel] connected in
            guard let self, let channel else {return}
            if target == profile {
                phoneApproved=false
                verification=""
                awaitingReceipt=false
            }
            if !connected {
                online.remove(target)
                heartbeat.removeValue(forKey:target)
                removeSource(.remote(target))
                return
            }
            guard unlocked, macSessionUnlocked else {channel.close();return}
            retries.removeValue(forKey: target)?.cancel()
            if credentials[target] != nil {
                markOnline(target)
            } else if target == profile, now < expires, !channel.verificationCode.isEmpty {
                clearPairingClipboard()
                verification = channel.verificationCode
                approvalDeadline = min(expires,now+90)
                link = "등록 승인 대기 중"
            } else {channel.close();retry(target)}
        }
        channel.onState = { [weak self] text in
            guard let self, target == profile, text != "보안 연결됨" else {return}
            link = target == .visionPro ? text.replacingOccurrences(of:"iPhone",with:"Vision Pro") : text
        }
        channel.onFailure = { [weak self] in self?.retry(target) }
    }

    private func markOnline(_ target: RemoteProfile) {
        online.insert(target)
        heartbeat[target] = now
        if target == profile { link="보안 연결됨"; failures=0 }
        channels[target]?.send(Data("ready".utf8))
    }

    private func host(_ target: RemoteProfile, key: String) {
        if credentials[target] == key { return }
        credentials[target] = key
        channels[target]?.host(code:key, rotating:UserDefaults.standard.bool(forKey:discoveryKey(target)))
    }

    func approve() {
        guard phoneApproved, unlocked, macSessionUnlocked, !verification.isEmpty, now < approvalDeadline,
              let key=wire.pairingKey, wire.verificationCode == verification else {return}
        do {
            UserDefaults.standard.removeObject(forKey: discoveryPreference)
            rotatesDiscovery=false
            try store.save(key)
            credential=key
            clearPairingClipboard()
            verification=""
            code=""
            migrating=false
            registered=true
            awaitingReceipt=true
            approvalDeadline=now+12
            wire.send(Data("approved".utf8))
        } catch {
            wire.close()
            storeError=true
            link="키체인에 등록 정보를 저장하지 못했습니다."
        }
    }

    func restore() {
        guard unlocked else {return}
        syncRegisteredRemotes()
        let other: RemoteProfile = profile == .iphone ? .visionPro : .iphone
        let alternate = other == .iphone ? PairStore() : PairStore(service: "kr.leeslab.VoiceRemote.pairing.visionPro")
        if let record = try? alternate.load(), !record.legacy {host(other, key:record.key)}
        do {
            let record=try store.load()
            registered=record?.legacy == false
            migrating=record?.legacy == true
            credential=record?.key ?? UUID().uuidString
            code=record == nil ? credential : ""
            expires=registered ? 0 : now+300
            storeError=false
            rotatesDiscovery = registered && UserDefaults.standard.bool(forKey: discoveryPreference)
            if registered {
                link = paired ? "보안 연결됨" : (profile == .iphone ? "iPhone 연결을 기다리는 중" : "Vision Pro 연결을 기다리는 중")
                host(profile, key: credential)
            } else { wire.host(code:credential, rotating:false) }
        } catch {
            storeError=true
            link="키체인을 열 수 없습니다. 잠금 해제 후 다시 시도하세요."
        }
    }

    private func observePrivacy() {
        func observe(_ center:NotificationCenter, _ name:Notification.Name, _ block:@escaping(Bridge)->Void) {
            let token=center.addObserver(forName:name,object:nil,queue:.main) { [weak self] _ in
                if let self {block(self)}
            }
            observations.append((center,token))
        }
        let ws=NSWorkspace.shared.notificationCenter
        for event in [NSWorkspace.willSleepNotification,NSWorkspace.screensDidSleepNotification,NSWorkspace.sessionDidResignActiveNotification] {
            observe(ws,event){$0.suspended=true;$0.updateLock()}
        }
        for event in [NSWorkspace.didWakeNotification,NSWorkspace.screensDidWakeNotification,NSWorkspace.sessionDidBecomeActiveNotification] {
            observe(ws,event){$0.suspended=false;$0.updateLock()}
        }
        let dc=DistributedNotificationCenter.default()
        observe(dc,.init("com.apple.screenIsLocked")){$0.suspended=true;$0.updateLock()}
        observe(dc,.init("com.apple.screenIsUnlocked")){$0.suspended=false;$0.updateLock()}
    }

    func updateLock() {
        let allowed = !suspended && macSessionUnlocked
        guard allowed != unlocked else {return}
        unlocked=allowed
        if !allowed && session.direct {session.cancelDirect()}
        session.screenUnlocked=allowed
        if allowed {restore();return}
        profileEpoch = UUID()
        retries.values.forEach { $0.cancel() }
        retries.removeAll()
        pending = nil
        clearPairingClipboard()
        arm(false, manual:false)
        timeSetting.close()
        credentials.removeAll()
        channels.values.forEach { $0.close() }
        code=""; credential=""; verification=""
        link="Mac 잠금을 해제한 뒤 다시 시작하세요"
    }
    deinit {
        timer?.invalidate()
        clipboardJob?.cancel()
        if let count=clipboardChangeCount, NSPasteboard.general.changeCount == count { NSPasteboard.general.clearContents() }
        for (center,token) in observations {center.removeObserver(token)}
    }

    private func retry(_ target: RemoteProfile) {
        retries.removeValue(forKey: target)?.cancel()
        let job = DispatchWorkItem { [weak self] in
            guard let self, unlocked, macSessionUnlocked, !online.contains(target) else {return}
            if let key = credentials[target] {
                channels[target]?.host(code:key, rotating:UserDefaults.standard.bool(forKey:discoveryKey(target)))
            } else if target == profile && !credential.isEmpty {
                if registered {host(target, key:credential)}
                else if migrating {wire.host(code:credential)} else {reset()}
            }
        }
        retries[target] = job
        failures = min(failures+1,5)
        DispatchQueue.main.asyncAfter(deadline:.now()+Double(failures),execute:job)
    }
    func reset() {
        guard unlocked, session.phase == .idle else {return}
        profileEpoch = UUID()
        clearPairingClipboard()
        wire.close()
        retries.removeValue(forKey:profile)?.cancel()
        credentials.removeValue(forKey:profile)
        do {
            try store.delete()
            UserDefaults.standard.removeObject(forKey: discoveryPreference)
            rotatesDiscovery=false
            restore()
        } catch {storeError=true;link="키체인 저장 실패 · 기존 등록 유지"}
    }
    var qr:CGImage? {
        guard !code.isEmpty, !registered, verification.isEmpty, unlocked else {return nil}
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(code.utf8)
        guard let image = filter.outputImage else{return nil}
        return CIContext().createCGImage(image,from:image.extent)
    }
}
final class Delegate:NSObject,NSApplicationDelegate {
    weak var bridge:Bridge?
    func applicationShouldTerminate(_ sender:NSApplication)->NSApplication.TerminateReply {
        guard let b=bridge,b.session.phase != .idle else{return .terminateNow}
        b.shutdown()
        Timer.scheduledTimer(withTimeInterval:0.25,repeats:true){t in
            if b.session.phase == .idle { t.invalidate(); sender.reply(toApplicationShouldTerminate:true) }
        }
        return .terminateLater
    }
}
@main struct BridgeApp:App {
    @NSApplicationDelegateAdaptor(Delegate.self) var delegate
    @StateObject var b=Bridge()
    var body: some Scene {
        Window("Airo",id:"connect") {
            Dashboard(b:b).onAppear{delegate.bridge=b;NSApp.activate(ignoringOtherApps:true)}
        }.windowStyle(.hiddenTitleBar).windowResizability(.contentSize)
        MenuBarExtra("Airo",systemImage:b.status=="듣는 중" ? "mic.fill":"waveform") {MenuContent(b:b)}
    }
}
struct MenuContent:View {
    @ObservedObject var b:Bridge
    @Environment(\.openWindow) var openWindow
    var body:some View {
        Text(localized(b.link));Text(localized(b.status))
        Toggle("AirPods 리모컨",isOn:Binding(get:{b.armed},set:{b.arm($0)})).disabled(!b.available && !b.armed)
        if let label = b.airPodsRecordingLabel { Text(verbatim: label) }
        Button("연결 화면"){openWindow(id:"connect");NSApp.activate(ignoringOtherApps:true)}
        Button("듣기 종료"){b.stopAll()}
        Button("Airo 종료"){NSApp.terminate(nil)}
    }
}
