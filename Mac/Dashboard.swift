import SwiftUI

struct Dashboard: View {
    @ObservedObject var b: Bridge
    @AppStorage("didReadSetup") private var didRead = false
    @State private var setup = false
    @State private var micReady = virtualMicID != 0
    @State private var help = false
    @State private var reveal = false
    @State private var reset = false
    private var idle: Bool { b.session.phase == .idle }
    private var live: Bool { b.session.phase == .live }
    private var tint: Color { live ? .red : .blue }
    private var notice: String {
        "AirPods 설정에 따라 마이크를 끌 때 Siri 또는 ‘마이크 끔’ 배너가 잠시 표시될 수 있습니다. 정상적인 동작입니다."
    }
    var body: some View {
        VStack(spacing: 18) {
            if !b.unlocked {
                Label("Mac 잠금을 해제한 뒤 다시 시작하세요",systemImage:"lock.fill")
            } else if !b.verification.isEmpty && idle {
                VStack(spacing:18) {
                    Label("기기 확인",systemImage:"lock.shield").font(.title2.bold())
                    Text("두 기기의 숫자가 같을 때만 승인하세요.")
                    Text(verbatim:b.verification).font(.largeTitle.monospacedDigit().bold()).privacySensitive()
                    if !b.phoneApproved {Text(b.profile == .iphone ? "iPhone에서 먼저 승인하세요." : "Vision Pro에서 먼저 승인하세요.").foregroundStyle(.secondary)}
                    HStack {
                        Button("거절",role:.destructive){b.reset()}
                        Button("승인"){b.approve()}.buttonStyle(.borderedProminent).disabled(!b.phoneApproved)
                    }
                }.padding(24)
            } else if (!didRead || help) && idle {
                ScrollView { guide }.frame(height:min(670,(NSScreen.main?.visibleFrame.height ?? 820)-130))
            } else {
                HStack(spacing: 10) {
                    Image("RemoteMark").resizable().frame(width: 36,height: 36)
                        .clipShape(.rect(cornerRadius: 9)).accessibilityHidden(true)
                    Text("Airo").font(.title2.bold())
                    Spacer()
                    Button { setup = true } label: {
                        Label("가상 마이크",systemImage:"mic.circle")
                    }.buttonStyle(.borderless).disabled(!idle)
                    Button { help = true } label: {
                        Label("사용법",systemImage:"questionmark.circle")
                    }.buttonStyle(.borderless).disabled(!idle)
                }
                if DriverInstaller.needsUpdate && idle && micReady {
                    Button("가상 마이크 보안 업데이트가 있습니다.") {setup=true}
                }
                if !micReady && idle { MicrophoneSetup() } else { controls }
            }
        }
        .padding(.horizontal,26).padding(.bottom,24).padding(.top,32)
        .frame(width:500)
        .background {
            LinearGradient(colors:[Color.cyan.opacity(0.13), Color.blue.opacity(0.045), .clear],
                           startPoint:.topLeading,endPoint:.bottomTrailing).ignoresSafeArea()
        }
        .onReceive(Timer.publish(every:2,on:.main,in:.common).autoconnect()) { _ in micReady = virtualMicID != 0 }
        .sheet(isPresented:$setup) {
            VStack {
                MicrophoneSetup()
                Button("닫기"){setup=false}.keyboardShortcut(.cancelAction).padding(.bottom,20)
            }
        }
        .onChange(of:b.profile) { _,_ in reveal=false; reset=false }
        .onChange(of:b.code) { _,_ in reveal=false }
        .onChange(of:b.verification) { _,value in
            if !value.isEmpty {help=false;reset=false;setup=false}
        }
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.didResignActiveNotification)) { _ in reveal=false }
        .onChange(of:b.paired) { _, paired in if paired {reveal=false} }
        .onChange(of:b.session.phase) { _, phase in
            if phase != .idle {help=false;setup=false;didRead=true}
        }
    }

    private var guide: some View {
        VStack(spacing: 20) {
            Image("RemoteMark").resizable().frame(width:88,height:88)
                .clipShape(.rect(cornerRadius:22)).shadow(color:.blue.opacity(0.2),radius:14,y:6)
                .accessibilityHidden(true)
            VStack(spacing:5) {
                Text("Airo").font(.largeTitle.bold())
                Text("AirPods, iPhone 또는 Vision Pro로 Mac의 Skydive를 제어하세요.").foregroundStyle(.secondary)
            }
            VStack(alignment:.leading,spacing:16) {
                step("macbook","Mac 준비하기","Skydive를 열고 음성 모드를 꺼 주세요. 가상 마이크가 없으면 아래에서 설치하세요. 제어 권한을 요청하면 Skydive만 선택하세요.")
                Button(localized(micReady ? "Airo Mic 준비됨 · 자세히" : "가상 마이크 설치")){ setup=true }.buttonStyle(.borderless)
                Divider()
                step("airpodspro","AirPods으로 바로 시작","Mac 사운드 출력에서 AirPods을 선택하고 리모컨을 켜세요. 마이크 접근을 허용한 뒤 스템을 한 번 누르면 시작하고, 다시 누르면 듣기와 작업이 중단됩니다.")
                Divider()
                step("iphone","iPhone으로 연결하려면","같은 Wi-Fi에서 iPhone의 Airo로 QR 코드를 한 번 스캔하세요. 이후에는 자동으로 연결됩니다.")
                Divider()
                step("visionpro","Vision Pro로 연결하려면","기기 등록 관리에서 Vision Pro를 선택하고 연결 코드를 복사하세요. Vision Pro의 Airo에 붙여넣은 뒤 두 기기의 숫자를 확인하고 승인하세요. iPhone 등록은 유지됩니다.")
            }.panel()
            Text(localized(notice)).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            Button(localized(didRead ? "닫기" : "시작하기")) { didRead=true; help=false }
                .buttonStyle(.borderedProminent).controlSize(.large).keyboardShortcut(.defaultAction)
        }
    }

    private func step(_ symbol:String,_ title:String,_ detail:String) -> some View {
        HStack(alignment:.top,spacing:14) {
            Image(systemName:symbol).font(.title2).foregroundStyle(.blue).frame(width:30)
            VStack(alignment:.leading,spacing:5) {
                Text(localized(title)).font(.headline)
                Text(localized(detail)).foregroundStyle(.secondary).lineSpacing(2).fixedSize(horizontal:false,vertical:true)
            }
        }
    }

    private var action: String {
        if !idle { return b.session.direct ? "듣기 및 작업 중단" : "듣기 종료" }
        if !b.trusted { return "Skydive 제어 허용" }
        if b.armed { return "AirPods으로 말하기" }
        return b.available ? "AirPods 리모컨 켜기" : "\((b.online.contains(.iphone) ? RemoteProfile.iphone : b.online.first ?? b.profile).title)에서 말하기"
    }

    private var controls: some View {
        VStack(spacing:16) {
            VStack(spacing:10) {
                HStack(spacing:20) {
                    wave
                    Button {
                        if !idle {
                            b.stopAll()
                        } else if !b.trusted { _ = canControlSkydive(prompt:true) }
                        else if b.armed { b.localPress() }
                        else { b.arm(true) }
                    } label: {
                        Image(systemName: !idle ? "stop.fill" : !b.trusted ? "lock.open" : b.armed ? "mic.fill" : b.available ? "airpodspro" : b.profile.symbol)
                            .font(.system(size:36,weight:.medium)).foregroundStyle(.white)
                            .frame(width:94,height:94).background(tint.gradient,in:Circle())
                            .overlay(Circle().stroke(.white.opacity(0.45),lineWidth:1))
                            .shadow(color:tint.opacity(0.27),radius:12,y:6)
                            .padding(8).background(tint.opacity(0.1),in:Circle())
                            .contentShape(Circle())
                    }.buttonStyle(.plain).accessibilityLabel(localized(action)).help(localized(action))
                        .disabled(b.session.phase == .stopping || (idle && b.trusted && !b.available && !b.armed))
                    wave.scaleEffect(x:-1)
                }.padding(.top,4)
                Text(localized(b.status)).font(.title.bold()).multilineTextAlignment(.center)
                if live {
                    Text(verbatim: (b.owner?.title ?? "Airo") + (b.peakDB <= -95 ? "  ·  −∞ dBFS" : "  ·  \(b.peakDB) dBFS"))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .accessibilityValue("Buffer interruptions \(b.session.outputGaps)")
                }
                Text(localized(idle && b.trusted && !b.available && !b.armed && b.online.isEmpty ? "AirPods 또는 \(b.profile.title)을 연결하세요" : action))
                    .foregroundStyle(.secondary)
            }
            VStack(alignment:.leading,spacing:12) {
                Toggle(isOn:Binding(get:{b.armed},set:{b.arm($0)})) {
                    Label("AirPods 리모컨",systemImage:"airpodspro").font(.headline).frame(maxWidth:.infinity,alignment:.leading)
                }.toggleStyle(.switch).disabled(!b.armed && (!b.available || !idle))
                if b.armed {
                    if let label = b.airPodsRecordingLabel {
                        Label(label, systemImage: "waveform")
                            .font(.subheadline.weight(.medium))
                    }
                    Text("AirPods 마이크 전용  ·  한 번 눌러 시작, 다시 눌러 중단")
                    Text("다른 앱의 재생 버튼도 마이크를 켤 수 있습니다.").font(.caption)
                    Text(localized(notice)).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                } else {
                    Text(localized(b.available ? "Mac에 직접 연결됨 · iPhone 없이 사용 가능" : "Mac의 사운드 출력에서 AirPods을 선택하세요.")).foregroundStyle(.secondary)
                }
                SilencePicker(sync: b.timeSetting)
                Divider()
                Text("마이크를 켠 기기로 자동 전환됩니다.").font(.subheadline).foregroundStyle(.secondary)
                if !b.online.isEmpty {
                    HStack(spacing:16) {
                        ForEach(RemoteProfile.allCases.filter { b.online.contains($0) }) { peer in
                            Label(peer.title,systemImage:peer.symbol).foregroundStyle(.green)
                        }
                    }.font(.subheadline.weight(.medium))
                }
                Text("기기 등록 관리").font(.headline)
                Picker("기기 등록 관리", selection: Binding(get: { b.profile }, set: { b.selectProfile($0) })) {
                    ForEach(RemoteProfile.allCases) { profile in Text(profile.title).tag(profile) }
                }.pickerStyle(.segmented).disabled(!b.canSwitchProfile)
                HStack {
                    Label(b.profile.title,systemImage:b.profile.symbol).font(.headline)
                    Spacer()
                    Text(localized(b.link)).foregroundStyle(b.paired ? Color.green : .secondary).multilineTextAlignment(.trailing)
                }
                if b.storeError { Button("키체인 다시 열기"){b.restore()} }
                else if b.migrating {
                    Text("기존 등록 확인 중")
                    Button("새 QR 코드 표시"){b.reset()}
                } else if b.registered || b.paired {
                    HStack {
                        Text(localized("등록된 \(b.profile.title) 자동 연결")).foregroundStyle(.secondary)
                        Spacer()
                        resetButton
                    }
                } else {
                    HStack(spacing:16) {
                        if b.profile == .iphone, let image=b.qr {
                            Image(decorative:image,scale:1).interpolation(.none).resizable()
                                .frame(width:148,height:148).padding(15).background(.white,in:.rect(cornerRadius:12))
                                .accessibilityLabel("iPhone 연결 QR 코드")
                        }
                        VStack(alignment:.leading,spacing:12) {
                            Text(b.profile == .iphone ? "QR 코드를 스캔하고 두 기기의 숫자를 확인한 뒤 iPhone과 Mac 순서로 승인하세요." : "연결 코드를 복사해 Vision Pro에 붙여넣으세요. 두 기기의 숫자를 확인한 뒤 Vision Pro와 Mac 순서로 승인하세요.").fixedSize(horizontal:false,vertical:true)
                            Button(localized(reveal ? "코드 숨기기" : "직접 입력용 코드")){reveal.toggle()}
                            if b.profile == .visionPro {
                                Button(b.pairingCodeCopied ? "복사됨" : "연결 코드 복사") { b.copyPairingCode() }
                                Text("같은 Apple 계정의 공통 클립보드를 사용할 수 있습니다. Mac의 복사 내용은 변경되지 않은 경우 90초 후 지워집니다.").font(.caption).foregroundStyle(.secondary)
                            }
                            resetButton
                        }
                    }
                    Text("보안을 위해 연결 코드는 5분 후 만료됩니다.").font(.caption)
                    if reveal { Text(verbatim:b.code).font(.system(.caption,design:.monospaced)).privacySensitive() }
                }
            }.panel()
            HStack {
                if b.trusted {
                    Label("Skydive 제어 허용됨",systemImage:"checkmark.circle.fill").foregroundStyle(.secondary)
                } else {
                    Button("Skydive 제어 허용"){ _ = canControlSkydive(prompt:true) }
                }
                Spacer()
                if b.armed { Text(verbatim:String(format:localized("버튼 신호 %lld회 · 입력 %lld회"),Int64(b.signals),Int64(b.presses))).monospacedDigit() }
                else { Text("창을 닫아도 메뉴 막대에서 실행됩니다.") }
            }.font(.caption).foregroundStyle(.secondary)
        }
    }

    private var meterScale: CGFloat {
        live ? min(1.35, max(0.08, CGFloat(60+b.peakDB)/45)) : 1
    }

    private var wave: some View {
        HStack(spacing:4) {
            ForEach(Array([6,11,19,9,28,44,21,13,37,62,33,18].enumerated()),id:\.offset) { i,h in
                Capsule().fill(tint.opacity(0.16 + Double(i)*0.045)).frame(width:3,height:CGFloat(h) * meterScale)
            }
        }.accessibilityHidden(true)
    }

    private var resetButton: some View {
        Button(localized(b.registered ? "\(b.profile.title) 등록 해제" : "연결 코드 재발급")){reset=true}
            .buttonStyle(.borderless).disabled(b.storeError || !idle)
            .alert("새 연결 코드를 발급할까요?",isPresented:$reset) {
                Button("취소",role:.cancel){}
                Button("재발급",role:.destructive){reveal=false;b.reset()}
            } message:{Text("선택한 \(b.profile.title)의 등록만 해제됩니다. 다른 기기의 등록은 유지됩니다. 새 코드로 다시 연결하세요.")}
    }
}

private extension View {
    func panel() -> some View {
        padding(18).frame(maxWidth:.infinity,alignment:.leading)
            .background(.regularMaterial,in:.rect(cornerRadius:20))
            .overlay(RoundedRectangle(cornerRadius:20).stroke(.primary.opacity(0.07)))
    }
}
