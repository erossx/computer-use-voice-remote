import SwiftUI
import AVFoundation
#if os(iOS)
import VisionKit
#endif

class Remote:ObservableObject {
    let wire = Wire(), mic = Mic()
    let timeSetting = SilenceSync()
    private func syncSettings() {
        guard registered, !legacy, !paused, !background else {timeSetting.close();return}
        timeSetting.configure("mac", key: saved, host: false) { [weak self] in
            guard let self else {return false}
            return registered && !legacy && !paused && !background
        }
    }
    #if os(iOS)
    private let headset=Headset()
    @Published var armed=false
    @Published var arming=false
    private var headsetRequest=UUID()
    func setAirPods(_ on:Bool) {
        headsetRequest=UUID()
        let id=headsetRequest
        if !on {
            if armed && wanted {finish(cancel:true)}
            armed=false;arming=false
            if headset.enabled {headset.disable()}
            mic.headsetID=nil
            return
        }
        guard connected,!wanted,!waitingForMac else {return}
        arming=true
        AVAudioApplication.requestRecordPermission { [weak self] ok in
            DispatchQueue.main.async {
                guard let self,self.headsetRequest==id,self.connected else{return}
                guard ok else {self.arming=false;self.status="마이크 권한을 허용하세요";return}
                do {
                    try self.headset.arm()
                    DispatchQueue.main.asyncAfter(deadline:.now()+0.8){[weak self] in
                        guard let self,self.headsetRequest==id else{return}
                        do {
                            try self.headset.confirm()
                            self.mic.headsetID=self.headset.uid
                            self.arming=false;self.armed=true;self.status="AirPods 대기 중"
                        } catch {self.setAirPods(false);self.status="AirPods 입력을 확인할 수 없습니다"}
                    }
                } catch {self.arming=false;self.status="AirPods을 iPhone에 연결하세요"}
            }
        }
    }
    #else
    private let armed = false
    private let arming = false
    #endif
    @Published var code = ""
    @Published private(set) var verification = ""
    @Published private(set) var confirmed = false
    private var enrollmentDeadline:TimeInterval?
    private var legacy=false
    @Published private(set) var registered = false
    @Published var storeWarning = ""
    @Published private(set) var paused = false
    private var saved: String?
    private let store = PairStore()
    private var retryJob: DispatchWorkItem?
    private var failures = 0
    private var background = false
    private var requestID = UUID()
    @Published var status = "Mac에서 Airo를 열어주세요"
    @Published var connected = false
    @Published var live = false
    @Published var wanted = false
    @Published var level:Float = 0
    @Published var held = false
    private var quiet = SilenceTimeout()
    private var uptime: Double { ProcessInfo.processInfo.systemUptime }
    var timer: Timer?
    var last = Date()
    var waitingForMac=false
    init() {
        timeSetting.changed = { [weak self] in self?.quiet.changeDuration($0) }
        #if os(iOS)
        headset.press = { [weak self] in
            guard let self,self.armed else{return}
            if self.wanted {self.finish(cancel:true)} else {self.begin()}
        }
        headset.mute = { [weak self] in
            guard let self,self.armed,self.wanted else{return}
            self.finish(cancel:true)
        }
        headset.lost = { [weak self] in
            self?.setAirPods(false)
            self?.status="AirPods 연결 중단"
        }
        #endif
        wire.onState = { [weak self] value in self?.status=value }
        wire.onFailure = { [weak self] in self?.retry() }
        wire.onConnected = { [weak self] ok in
            guard let self else{return}
            connected=false
            confirmed=false
            verification=""
            enrollmentDeadline=nil
            if !ok {
                waitingForMac=false;silence()
                #if os(iOS)
                setAirPods(false)
                #endif
                return
            }
            guard !background,!paused else {wire.close();return}
            retryJob?.cancel()
            enrollmentDeadline=ProcessInfo.processInfo.systemUptime+90
            if !registered || legacy {
                verification=wire.verificationCode
                status="등록 승인 대기 중"
            }
        }
        wire.onMessage = { [weak self] data in
            guard let self, !self.background, !self.paused else{return}
            let message=String(decoding:data,as:UTF8.self)
            if !connected {
                if message=="approved",confirmed,!verification.isEmpty,let key=wire.pairingKey {
                    do {
                        try store.save(key)
                        saved=key
                        code=""
                        legacy=false
                        registered=true
                        verification=""
                        storeWarning=""
                        send("stored")
                    } catch {
                        storeWarning="키체인에 등록 정보를 저장하지 못했습니다."
                        disconnect()
                    }
                } else if message=="ready",registered,!legacy,verification.isEmpty {
                    connected=true
                    syncSettings()
                    enrollmentDeadline=nil
                    failures=0
                    last=Date();status="대기 중";send("ping")
                    send("discovery-rotation-v1")
                }
                return
            }
            if message=="pong" {last=Date();return}
            waitingForMac = message=="종료 확인 중"
            status=message
            if message=="듣는 중" {
                guard wanted else {send("off");return}
                do {
                    #if os(iOS)
                    guard !armed || headset.current else {throw Headset.Failure.unavailable}
                    #endif
                    try mic.start(deliver:{ [weak self] packet, power in
                        guard let self, self.live else{return}
                        #if os(iOS)
                        guard !self.armed || self.headset.current else{return}
                        #endif
                        let now = uptime
                        if quiet.expired(now: now) { finish(cancel:true); return }
                        quiet.observe(rms: power, seconds: Double(packet.count / 2) / 48_000, now: now)
                        level=power
                        wire.send(Data([1])+packet)
                    },failed:{[weak self] in self?.finish(cancel:self?.armed == true)})
                    quiet.start(now: uptime)
                    live=true
                    #if os(iOS)
                    headset.listening(true)
                    UIImpactFeedbackGenerator(style:.medium).impactOccurred()
                    #endif
                } catch {finish(cancel:armed);status="마이크를 열 수 없습니다"}
            } else if message != "준비 중" {silence()}
        }
        timer=Timer(timeInterval:0.45,repeats:true){[weak self] _ in
            guard let self else{return}
            if let until=enrollmentDeadline,ProcessInfo.processInfo.systemUptime>=until {
                disconnect();status="등록을 다시 시작하세요.";return
            }
            guard connected else{return}
            // A stalled microphone may stop delivering audio callbacks entirely.
            if live && quiet.expired(now: uptime) { finish(cancel:true); return }
            if Date().timeIntervalSince(last)>4 {
                wire.close();retry()
            } else {send("ping")}
        }
        RunLoop.main.add(timer!,forMode:.common)
        restore()
    }
    func restore() {
        do {
            let record=try store.load()
            saved=record?.key
            legacy=record?.legacy == true
            storeWarning = ""
            registered = saved != nil
            if saved != nil {join()}
        } catch {storeWarning = "키체인을 읽을 수 없습니다. 잠금 해제 후 앱을 다시 여세요."}
    }
    private func retry() {
        retryJob?.cancel()
        guard !paused,!background,let saved else {return}
        failures = min(failures+1,5)
        status="등록된 Mac에 다시 연결 중"
        let job = DispatchWorkItem { [weak self] in
            guard let self,!self.paused,!self.background,!self.connected,self.saved==saved else {return}
            self.join()
        }
        retryJob=job
        DispatchQueue.main.asyncAfter(deadline:.now()+Double(failures),execute:job)
    }
    func suspend() {
        background=true
        timeSetting.close()
        silence()
        #if os(iOS)
        setAirPods(false)
        #endif
        code=""
        retryJob?.cancel()
        wire.close()
    }
    func resume() {
        guard background else {return}
        background=false
        if !paused,saved != nil {join()}
    }
    func disconnect() {
        paused=true
        timeSetting.close()
        retryJob?.cancel()
        if wanted {finish(cancel:armed)}
        wire.close()
        status="자동 연결 일시 정지"
    }
    func forget() {
        do {try store.delete()} catch {storeWarning="등록 삭제 실패 · 키체인을 확인하세요";return}
        disconnect()
        legacy=false;saved=nil;registered=false;code="";storeWarning=""
        status="Mac에서 새 QR 코드를 발급하세요"
    }
    func confirm() {
        guard !verification.isEmpty, !confirmed, !background, !paused, wire.verificationCode==verification else {return}
        confirmed=true
        status="Mac에서 승인을 기다리는 중"
        send("confirm")
    }
    func join() {
        if let saved {
            retryJob?.cancel()
            paused=false
            syncSettings()
            wire.join(code:saved)
            return
        }
        guard let uuid=UUID(uuidString:code.trimmingCharacters(in:.whitespacesAndNewlines)) else {status="연결 코드를 확인하세요";return}
        retryJob?.cancel()
        paused=false
        code=""
        wire.join(code:uuid.uuidString)
    }
    func send(_ word:String) {wire.send(Data(word.utf8))}
    func begin() {
        guard connected,!wanted,!waitingForMac,!arming else{return}
        #if os(iOS)
        if armed && !headset.current {setAirPods(false);return}
        #endif
        let token=UUID()
        requestID=token
        wanted=true
        status="마이크 준비 중"
        AVAudioApplication.requestRecordPermission { [weak self] ok in
            DispatchQueue.main.async {
                guard let self,self.requestID==token,self.wanted,self.connected else{return}
                guard ok else {self.wanted=false;self.status="설정에서 마이크 권한을 허용하세요";return}
                self.status="Mac 준비 중"
                self.send("on")
            }
        }
    }
    func silence() {
        requestID=UUID()
        quiet = SilenceTimeout()
        wanted=false;live=false;level=0;mic.stop()
        #if os(iOS)
        headset.listening(false)
        #endif
    }
    func finish(cancel:Bool=false) {
        let hadRequest = wanted && status != "마이크 준비 중"
        silence()
        send(cancel ? "cancel":"off")
        if hadRequest {waitingForMac=true;status="종료 확인 중"} else {status="대기 중"}
    }
}
#if os(iOS)
@main struct RemoteApp:App {
    @StateObject var model=Remote()
    var body:some Scene { WindowGroup {RemoteView(r:model)} }
}
struct RemoteView:View {
    @ObservedObject var r:Remote
    @Environment(\.scenePhase) var phase
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State var scan=false
    @State var manual=false
    @State private var manualCode=""
    @State var forgetting=false
    @State var holding=false
    @State private var guide=false
    @AppStorage("skydiveRemoteGuideSeen") private var guideSeen=false
    @AppStorage("stopTaskWhenMicOff") private var stopTaskWhenMicOff = true
    private let sky=Color(red:0.08,green:0.52,blue:0.88)
    private var ink:Color {scheme == .dark ? .white:Color(red:0.04,green:0.17,blue:0.32)}
    private var surface:Color {scheme == .dark ? Color.white.opacity(0.08):Color.white.opacity(0.82)}
    private func finishSpeaking() {
        guard r.wanted else { return }
        r.finish(cancel: (r.armed || stopTaskWhenMicOff) && r.status != "마이크 준비 중")
    }
    private var home:some View {
        ZStack {
            LinearGradient(colors:scheme == .dark ? [Color(red:0.04,green:0.18,blue:0.31),Color(red:0.02,green:0.05,blue:0.12)] : [Color(red:0.75,green:0.91,blue:1),Color(red:0.95,green:0.98,blue:1)],startPoint:.topLeading,endPoint:.bottomTrailing).ignoresSafeArea()
            ScrollView {
                VStack(spacing:24) {
                    header
                    VStack(spacing:12) {
                        Label(localized(r.connected ? "Mac 연결됨" : "Mac 연결 대기"),systemImage:r.connected ? "lock.shield.fill":"laptopcomputer")
                            .font(.caption.weight(.semibold)).tracking(1.5).foregroundStyle(sky)
                        Text(localized(r.connected ? (r.live ? "지금 말씀하세요" : "마이크를 눌러 말하세요") : "Mac과 연결해 시작하세요"))
                            .font(.title2.bold()).multilineTextAlignment(.center)
                        Text(localized(r.status)).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }.padding(.top,12)
                    if !r.storeWarning.isEmpty {Label(localized(r.storeWarning),systemImage:"exclamationmark.triangle").font(.footnote).foregroundStyle(.orange)}
                    if !r.verification.isEmpty {
                        Text("두 기기의 숫자가 같을 때만 승인하세요.").multilineTextAlignment(.center)
                        Text(verbatim:r.verification).font(.largeTitle.monospacedDigit().bold()).privacySensitive()
                        if !r.confirmed {
                            Button("승인"){r.confirm()}.buttonStyle(.borderedProminent).controlSize(.large)
                        }
                        Button("거절",role:.destructive){r.disconnect()}
                    } else if r.connected { connectedControls } else { connectionControls }
                    Button {guide=true} label:{Label("설정 및 사용 방법",systemImage:"questionmark.circle").font(.subheadline.weight(.medium)).frame(minHeight:44)}
                }.padding(24).frame(maxWidth:560).frame(maxWidth:.infinity)
            }
        }.foregroundStyle(ink).tint(sky)
    }
    var body:some View {
        home
        .onAppear {if !guideSeen && r.verification.isEmpty {guide=true}}
        .onChange(of:r.verification) { _,value in if !value.isEmpty {guide=false;manual=false;scan=false} }
        .onChange(of:phase){_,p in if r.wanted && (p == .background || (p == .inactive && r.status != "마이크 준비 중")) {holding=false;r.finish(cancel:r.armed || stopTaskWhenMicOff)}
            if p != .active {manual=false;manualCode=""}
            if p == .background {holding=false;r.setAirPods(false);r.suspend()}
            if p == .active {r.resume()}
        }
        .privacySensitive()
        .overlay { if phase != .active {Color(uiColor:.systemBackground).ignoresSafeArea()} }
        .alert("등록된 Mac을 삭제할까요?",isPresented:$forgetting) {
            Button("취소",role:.cancel){}
            Button("삭제",role:.destructive){r.forget()}
        } message:{Text("다시 연결하려면 Mac의 Airo에서 iPhone 등록을 해제하고 새 QR 코드를 스캔하세요.")}
        .onChange(of:r.wanted){_,active in UIApplication.shared.isIdleTimerDisabled=active || r.armed}
        .onChange(of:r.armed){_,active in UIApplication.shared.isIdleTimerDisabled=active || r.wanted}
        .alert("Mac 연결 코드",isPresented:$manual){
            SecureField("연결 코드",text:$manualCode).privacySensitive().autocorrectionDisabled().textInputAutocapitalization(.never)
            Button("연결"){r.code=manualCode;manualCode="";r.join()};Button("취소",role:.cancel){manualCode=""}
        }
        .sheet(isPresented:$scan){NavigationStack{
            Scanner{value in scan=false;r.code=value;r.join()}.navigationTitle("QR 코드 스캔").toolbar{Button("닫기"){scan=false}}
        }}
        .sheet(isPresented:$guide,onDismiss:{guideSeen=true}) { guideView }
    }
    private var header:some View {
        HStack(spacing:12) {
            Image("RemoteMark").resizable().scaledToFit().frame(width:44,height:44).clipShape(RoundedRectangle(cornerRadius:12)).accessibilityHidden(true)
            VStack(alignment:.leading,spacing:3) {
                Text(verbatim: "Airo").font(.headline)
                Text("작업의 흐름을, 어디서나").font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength:4)
            Menu {
                Button("설정 및 사용 방법",systemImage:"questionmark.circle"){guide=true}
                if r.registered || r.connected {
                    if !r.paused {Button("자동 연결 일시 정지"){r.disconnect()}}
                    if r.registered {Button("Mac 등록 삭제",role:.destructive){forgetting=true}}
                }
            } label:{Image(systemName:"ellipsis").font(.title3.weight(.semibold)).frame(width:44,height:44).background(surface,in:Circle())}
            .accessibilityLabel("앱 및 연결 관리")
        }
    }
    private var microphone:some View {
        Image(systemName:r.live ? "stop.fill":r.wanted ? "ellipsis":"mic.fill")
            .font(.system(size:60,weight:.medium)).foregroundStyle(.white)
            .frame(width:170,height:170)
            .background(LinearGradient(colors:r.live ? [.orange,.red]:[Color(red:0.23,green:0.73,blue:1),Color(red:0.03,green:0.32,blue:0.76)],startPoint:.topLeading,endPoint:.bottomTrailing),in:Circle())
            .overlay(Circle().stroke(sky.opacity(0.18),lineWidth:12).scaleEffect(reduceMotion ? 1.1:1.1+min(CGFloat(r.level),0.2)))
            .shadow(color:sky.opacity(0.2),radius:24,y:12).padding(24).contentShape(Circle())
    }
    private var connectedControls:some View {
        VStack(spacing:20) {
            if r.held && !r.armed {
                microphone.gesture(DragGesture(minimumDistance:0).onChanged{_ in
                    if !holding {holding=true;r.begin()}
                }.onEnded{_ in holding=false;finishSpeaking()})
                .accessibilityElement().accessibilityLabel("누르고 말하기")
                .accessibilityAddTraits(.isButton)
                .accessibilityAction {if r.wanted {finishSpeaking()} else {r.begin()}}
                .accessibilityHint("이중 탭으로 듣기를 시작하거나 종료합니다")
            } else {
                Button {if r.wanted {finishSpeaking()} else {r.begin()}} label:{microphone}
                    .buttonStyle(.plain).accessibilityLabel(localized(r.wanted ? (stopTaskWhenMicOff ? "듣기 및 작업 중단":"듣기 종료"):"말하기 시작"))
            }
            Text(localized(r.armed ? "스템 한 번으로 시작 · 다시 누르면 작업 중단" : r.live ? (r.held ? "손을 떼면 종료됩니다":"다시 탭하면 종료됩니다") : "진동이 울리면 말씀하세요"))
                .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            VStack(alignment:.leading,spacing:18) {
                Toggle(localized(r.arming ? "AirPods 연결 확인 중":"AirPods 버튼과 마이크"),isOn:Binding(get:{r.armed || r.arming},set:{r.setAirPods($0)})).disabled(r.wanted || r.waitingForMac)
                if !r.armed {
                    Picker("말하기 방식",selection:$r.held){Text("탭하여 전환").tag(false);Text("누르고 말하기").tag(true)}.pickerStyle(.segmented).disabled(r.wanted)
                    Toggle("마이크를 끌 때 작업도 중단",isOn:$stopTaskWhenMicOff).disabled(r.wanted)
                }
                SilencePicker(sync: r.timeSetting)
            }.font(.subheadline).padding(20).background(surface,in:RoundedRectangle(cornerRadius:24))
            if r.armed {
                Label(localized(Headset.highQualityActive ? "AirPods 고음질 녹음" : "AirPods 표준 녹음"),systemImage:"waveform")
                    .font(.footnote.weight(.medium))
                Text("화면을 잠그면 음성 입력과 AirPods 리모컨이 꺼집니다.").font(.footnote)
                Label("AirPods 설정에 따라 마이크를 끌 때 Siri 또는 ‘마이크 끔’ 배너가 잠시 표시될 수 있습니다. 정상적인 동작입니다.",systemImage:"info.circle")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Button(role:.destructive){r.finish(cancel:true)} label:{Label("Skydive 작업 중단",systemImage:"stop.circle").frame(maxWidth:.infinity).padding(.vertical,6)}
                .buttonStyle(.bordered).controlSize(.large)
        }
    }
    private var connectionControls:some View {
        VStack(spacing:24) {
            Image(systemName:r.registered ? "laptopcomputer":"qrcode.viewfinder")
                .font(.system(size:76,weight:.light)).foregroundStyle(sky).frame(height:150).accessibilityHidden(true)
            VStack(alignment:.leading,spacing:16) {
                Label("Mac에서 Airo 실행",systemImage:"1.circle.fill")
                Label("iPhone과 Mac을 같은 Wi-Fi에 연결",systemImage:"2.circle.fill")
                Label(localized(r.registered ? "등록된 Mac에 자동으로 다시 연결":"Mac에 표시된 QR 코드 스캔"),systemImage:"3.circle.fill")
            }.font(.subheadline).frame(maxWidth:.infinity,alignment:.leading).padding(20).background(surface,in:RoundedRectangle(cornerRadius:24))
            if r.registered {
                SilencePicker(sync: r.timeSetting)
                Button {r.join()} label:{Text(localized(r.paused ? "자동 연결 재개":"지금 다시 연결")).frame(maxWidth:.infinity)}.buttonStyle(.borderedProminent).controlSize(.large)
                Button("다른 Mac 등록"){forgetting=true}.frame(minHeight:44)
            } else {
                Button {
                    AVCaptureDevice.requestAccess(for:.video){ok in DispatchQueue.main.async {
                        if ok && DataScannerViewController.isAvailable {scan=true} else {manual=true}
                    }}
                } label:{Label("QR 코드 스캔",systemImage:"qrcode.viewfinder").frame(maxWidth:.infinity)}.buttonStyle(.borderedProminent).controlSize(.large)
                Button("코드 직접 입력"){manual=true}.frame(minHeight:44)
            }
        }
    }
    private var guideView:some View {
        NavigationStack {
            ScrollView {
                VStack(alignment:.leading,spacing:26) {
                    Image("RemoteMark").resizable().scaledToFit().frame(width:80,height:80).clipShape(RoundedRectangle(cornerRadius:22)).accessibilityHidden(true)
                    Text("목소리로 시작하는\n새로운 작업 흐름").font(.largeTitle.bold())
                    Text("마이크를 켠 기기로 자동 전환됩니다.").foregroundStyle(.secondary)
                    guideSection("1. Mac 준비","Mac에서 Airo와 Skydive를 실행하세요. Mac의 ‘가상 마이크’에서 Airo Mic이 준비됐는지 확인하세요. 제어할 앱으로 Skydive만 선택하세요.","laptopcomputer")
                    guideSection("2. 한 번만 연결","두 기기를 같은 Wi-Fi에 연결하고 Mac의 QR 코드를 스캔하세요. 카메라 사용이 어려우면 연결 코드를 직접 입력할 수 있습니다. 등록 후에는 자동으로 다시 연결합니다.","qrcode")
                    Text("QR 코드를 스캔하고 두 기기의 숫자를 확인한 뒤 iPhone과 Mac 순서로 승인하세요.").font(.footnote)
                    guideSection("3. 탭하고 말하기","마이크 버튼을 누르고 진동이 울리면 말하세요. 다시 탭하거나 누른 손을 떼면 종료합니다. ‘마이크를 끌 때 작업도 중단’ 설정으로 종료 동작을 선택할 수 있습니다.","mic.fill")
                    guideSection("4. AirPods로 조작","AirPods를 iPhone에 연결한 뒤 ‘AirPods 버튼과 마이크’를 켜세요. 지원되는 버튼 입력에서 스템을 한 번 눌러 시작하고 다시 누르면 작업을 중단합니다. 사용하는 동안 앱을 화면에 열어 두세요.","airpodspro")
                    guideSection("Siri 또는 ‘마이크 끔’이 표시되나요?","AirPods 설정에 따라 마이크를 끌 때 Siri 또는 ‘마이크 끔’ 배너가 잠시 표시될 수 있습니다. 정상적인 동작입니다.","info.circle")
                    Text("이 안내는 홈 화면의 ‘설정 및 사용 방법’에서 언제든 다시 볼 수 있습니다.").font(.footnote).foregroundStyle(.secondary)
                    Button {guideSeen=true;guide=false} label:{Text("시작하기").frame(maxWidth:.infinity)}.buttonStyle(.borderedProminent).controlSize(.large)
                }.padding(24).frame(maxWidth:600).frame(maxWidth:.infinity)
            }.navigationTitle("시작 가이드").navigationBarTitleDisplayMode(.inline)
                .toolbar {ToolbarItem(placement:.confirmationAction){Button("완료"){guideSeen=true;guide=false}}}
        }.tint(sky)
    }
    private func guideSection(_ title:String,_ detail:String,_ icon:String)->some View {
        VStack(alignment:.leading,spacing:10) {
            Label(localized(title),systemImage:icon).font(.headline).foregroundStyle(sky)
            Text(localized(detail)).font(.body).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        }
    }
}
struct Scanner:UIViewControllerRepresentable {
    var found:(String)->Void
    func makeCoordinator()->Reader {Reader(found)}
    func makeUIViewController(context:Context)->DataScannerViewController {
        let v=DataScannerViewController(recognizedDataTypes:[.barcode(symbologies:[.qr])],recognizesMultipleItems:false)
        v.delegate=context.coordinator
        DispatchQueue.main.async {try? v.startScanning()}
        return v
    }
    func updateUIViewController(_ uiViewController:DataScannerViewController,context:Context){}
    final class Reader:NSObject,DataScannerViewControllerDelegate {
        var found:((String)->Void)?
        init(_ action:@escaping(String)->Void){found=action}
        func dataScanner(_ dataScanner:DataScannerViewController,didAdd addedItems:[RecognizedItem],allItems:[RecognizedItem]){
            for case .barcode(let item) in addedItems {
                if let value=item.payloadStringValue,UUID(uuidString:value) != nil {
                    dataScanner.stopScanning();found?(value);found=nil
                }
            }
        }
    }
}

#endif
