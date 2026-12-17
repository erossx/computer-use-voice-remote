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
    let wire = Wire(), session = Session()
    private let headsetEnd = HeadsetEnd()
    private let media = MediaButtons()
    @Published private(set) var armed = false
    @Published private(set) var available = false
    @Published var presses = 0
    @Published var signals = 0
    func arm(_ enabled:Bool) {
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
            guard airPodsInput() != nil, session.phase == .idle else {return}
            armed = true
            media.enable()
        } else {
            armed = false
            media.disable()
            session.cancelDirect()
        }
    }
    func localPress() {
        guard unlocked,armed,airPodsInput() != nil else {return}
        presses += 1
        session.toggleDirect()
    }
    @Published private(set) var peakDB = -96
    @Published var status = "대기 중"
    @Published var link = "연결 준비 중"
    @Published var paired = false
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
        retryJob?.cancel(); retryJob = nil
        clearPairingClipboard()
        wire.close() // invalidates Wire's pending callbacks before changing stores
        profile = next
        UserDefaults.standard.set(next.rawValue, forKey: "macRemoteProfile")
        registered=false; migrating=false; paired=false; phoneApproved=false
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
    private var discoveryPreference: String {
        profile == .iphone ? "pairedPeerRotatingDiscoveryV1" : "pairedPeerRotatingDiscoveryV1.visionPro"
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
    var lastPing = Date()
    init() {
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
            if self.armed {self.media.setListening(self.session.phase == .live)}
            else {self.wire.send(Data(text.utf8))}
        }
        wire.onMessage = { [weak self] data in
            guard let self, self.unlocked, macSessionUnlocked else {return}
            if !self.verification.isEmpty && data == Data("confirm".utf8) {
                self.phoneApproved=true
                return
            }
            if self.awaitingReceipt && data == Data("stored".utf8) {
                self.finishRegistration()
                return
            }
            guard self.paired else {return}
            if data == Data("discovery-rotation-v1".utf8) {
                if !self.rotatesDiscovery {
                    self.rotatesDiscovery = true
                    UserDefaults.standard.set(true, forKey: self.discoveryPreference)
                }
                return
            }
            if data == Data("ping".utf8) {
                self.lastPing = Date()
                self.wire.send(Data("pong".utf8))
            }
            if self.armed == true || self.session.direct == true {
                if data == Data("on".utf8) {self.wire.send(Data("Mac에서 AirPods 모드를 꺼주세요".utf8))}
                return
            }
            self.session.receive(data)
        }
        wire.onConnected = { [weak self] connected in
            guard let self else {return}
            phoneApproved=false
            paired = false
            verification = ""
            awaitingReceipt = false
            lastPing = Date()
            if !connected {
                if !session.direct {session.stop()}
                return
            }
            guard unlocked,macSessionUnlocked else {wire.close();return}
            failures = 0
            retryJob?.cancel()
            if registered {
                finishRegistration()
            } else if now < expires && !wire.verificationCode.isEmpty {
                clearPairingClipboard()
                verification = wire.verificationCode
                approvalDeadline = min(expires,now+90)
                link = "등록 승인 대기 중"
            } else { reset() }
        }
        wire.onState = { [weak self] text in
            guard let self, text != "보안 연결됨" else { return }
            self.link = self.profile == .visionPro ? text.replacingOccurrences(of: "iPhone", with: "Vision Pro") : text
        }
        wire.onFailure = { [weak self] in self?.retry() }
        observePrivacy()
        if unlocked { restore() } else {link="Mac 잠금을 해제한 뒤 다시 시작하세요"}
        timer = Timer(timeInterval:0.2,repeats:true) { [weak self] _ in
            guard let self else {return}
            updateLock()
            if unlocked && !registered && expires > 0 && (now >= expires || (!verification.isEmpty && now >= approvalDeadline)) {
                reset()
            }
            if awaitingReceipt && now >= approvalDeadline {reset()}
            let ready = airPodsInput() != nil
            if available != ready {available = ready}
            if !ready && armed {arm(false)}
            session.tick()
            let level = session.phase == .live ? Int(20 * log10(max(0.000016,session.consumePeak()))) : -96
            if peakDB != level { peakDB = level }
            if paired && Date().timeIntervalSince(lastPing)>4 {wire.close();retry()}
            let next = canControlSkydive()
            if trusted != next {trusted = next}
        }
        RunLoop.main.add(timer!,forMode:.common)
    }
    private func finishRegistration() {
        awaitingReceipt=false
        paired=true
        lastPing=Date()
        link="보안 연결됨"
        wire.send(Data("ready".utf8))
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
        do {
            let record=try store.load()
            registered=record?.legacy == false
            migrating=record?.legacy == true
            credential=record?.key ?? UUID().uuidString
            code=record == nil ? credential : ""
            expires=registered ? 0 : now+300
            storeError=false
            rotatesDiscovery = registered && UserDefaults.standard.bool(forKey: discoveryPreference)
            wire.host(code:credential, rotating:rotatesDiscovery)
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
        retryJob?.cancel()
        clearPairingClipboard()
        arm(false)
        wire.close()
        code=""; credential=""; verification=""
        link="Mac 잠금을 해제한 뒤 다시 시작하세요"
    }
    deinit {
        timer?.invalidate()
        clipboardJob?.cancel()
        if let count=clipboardChangeCount, NSPasteboard.general.changeCount == count { NSPasteboard.general.clearContents() }
        for (center,token) in observations {center.removeObserver(token)}
    }

    private var retryJob: DispatchWorkItem?
    func retry() {
        retryJob?.cancel()
        let epoch = profileEpoch
        let job = DispatchWorkItem { [weak self] in
            guard let self, self.profileEpoch == epoch, self.unlocked, !self.paired, !self.credential.isEmpty else {return}
            if !self.registered && !self.migrating {self.reset();return}
            self.wire.host(code:self.credential, rotating:self.rotatesDiscovery)
        }
        retryJob = job
        failures = min(failures+1,5)
        DispatchQueue.main.asyncAfter(deadline:.now()+Double(failures),execute:job)
    }
    func reset() {
        guard unlocked, session.phase == .idle else {return}
        profileEpoch = UUID()
        clearPairingClipboard()
        wire.close()
        retryJob?.cancel()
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
        b.session.stop()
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
        Button("연결 화면"){openWindow(id:"connect");NSApp.activate(ignoringOtherApps:true)}
        Button("듣기 종료"){if b.session.direct {b.session.cancelDirect()} else {b.session.stop()}}
        Button("Airo 종료"){NSApp.terminate(nil)}
    }
}
