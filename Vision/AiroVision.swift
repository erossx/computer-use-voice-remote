import SwiftUI

@main
struct AiroVision: App {
    @StateObject private var remote = Remote()
    var body: some Scene {
        WindowGroup {
            SpatialRemote(r: remote)
        }
        .windowStyle(.plain)
        .windowResizability(.contentSize)
    }
}

private struct SpatialRemote: View {
    @ObservedObject var r: Remote
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @AppStorage("visionHold") private var hold = false
    @AppStorage("visionCancel") private var cancel = true
    @State private var settings = false
    @State private var deleting = false
    @GestureState private var pinched = false
    @State private var holding = false

    var body: some View {
        Group {
            if r.connected {
                VStack(spacing: 12) {
                    control
                    HStack(spacing: 8) {
                        Text(localized(r.status))
                            .font(.headline).multilineTextAlignment(.center)
                            .fixedSize(horizontal:false,vertical:true)
                            .accessibilityAddTraits(.updatesFrequently)
                        Button { settings = true } label: {
                            Image(systemName:"ellipsis").frame(width:44,height:44)
                        }.buttonStyle(.borderless)
                            .accessibilityLabel("설정 및 사용 방법")
                            .popover(isPresented:$settings) { preferences }
                    }.padding(.leading,20).padding(.trailing,6)
                        .frame(minWidth:156, maxWidth:260).fixedSize(horizontal:false,vertical:true)
                        .glassBackgroundEffect(in: RoundedRectangle(cornerRadius:32, style:.continuous))
                }.padding(12)
            } else {
                pairing
            }
        }
        .onChange(of: phase) { _, next in
            if next == .active { r.resume(); return }
            holding = false
            if r.wanted && (hold || next == .background || r.status != "마이크 준비 중") { stop() }
            if next == .background { r.suspend() }
        }
        .onChange(of: r.connected) { _, connected in
            if !connected { holding = false; settings = false }
        }
        .onDisappear {
            if r.wanted { stop() }
            r.suspend()
        }
        .onAppear { if phase == .active { r.resume() } }
        .alert("Mac 등록 삭제", isPresented:$deleting) {
            Button("취소",role:.cancel) {}
            Button("Mac 등록 삭제",role:.destructive) { settings=false; r.forget() }
        }
    }

    private func stop() {
        if r.wanted { r.finish(cancel:cancel && r.status != "마이크 준비 중") }
    }

    private func toggle() {
        guard phase == .active else { return }
        if r.wanted { stop() } else { r.begin() }
    }

    @ViewBuilder private var control: some View {
        if hold {
            disk
                .contentShape(.interaction, Circle())
                .hoverEffect(.highlight)
                .gesture(DragGesture(minimumDistance:0)
                    .updating($pinched) { _, active, _ in active = true }
                    .onChanged { _ in
                        guard !holding, phase == .active, !r.waitingForMac else { return }
                        holding = true
                        r.begin()
                    }
                    .onEnded { _ in release() })
                .onChange(of: pinched) { _, down in if !down { release() } }
                .accessibilityElement(children:.ignore)
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel("누르고 말하기")
                .accessibilityAction { toggle() }
        } else {
            Button(action:toggle) { disk }
                .buttonStyle(LensPressStyle())
                .buttonBorderShape(.circle)
                .disabled(r.waitingForMac)
                .accessibilityLabel(localized(r.wanted ? (cancel ? "듣기 및 작업 중단" : "듣기 종료") : "말하기 시작"))
        }
    }

    private func release() {
        guard holding else { return }
        holding = false
        stop()
    }

    private var disk: some View {
        let active = r.live
        let strength = reduceMotion ? 0 : min(1, CGFloat(r.level) * 9)
        return ZStack {
            if opaque { Circle().fill(Color(white:0.16)) }
            Circle().fill(.radialGradient(
                colors:active ? [.mint.opacity(0.68), .teal.opacity(0.34), .cyan.opacity(0.15)] :
                    [.white.opacity(0.3), .white.opacity(0.035), .cyan.opacity(0.09)],
                center:UnitPoint(x:0.26,y:0.04),startRadius:0,endRadius:160))
            Circle().strokeBorder(.angularGradient(colors:[
                .white.opacity(0.13), .white.opacity(0.64), .white.opacity(0.08),
                .white.opacity(0.84), .white.opacity(0.12), .white.opacity(0.13)
            ],center:.center,startAngle:.zero,endAngle:.degrees(360)),lineWidth:1.4)
            Circle().trim(from:0.59,to:0.84)
                .stroke(.white.opacity(0.25),style:StrokeStyle(lineWidth:5,lineCap:.round))
                .padding(5).blur(radius:3).allowsHitTesting(false)
            Circle().strokeBorder(.mint.opacity(active ? 0.45 + strength * 0.5 : 0),lineWidth:2+5*strength)
                .padding(7).animation(reduceMotion ? nil : .smooth(duration:0.13),value:strength)
            if r.waitingForMac || (r.wanted && !active) {
                ProgressView().controlSize(.large)
            } else {
                Image(systemName:active ? "stop.fill":"mic.fill")
                    .font(.system(size:active ? 45:60,weight:.medium))
                    .foregroundStyle(.white)
                    .shadow(color:.black.opacity(0.16),radius:4,y:2)
            }
        }
        .frame(width:154,height:154)
        .glassBackgroundEffect(.plate, in:Circle())
        .contentShape(Circle())
        .animation(reduceMotion ? nil : .smooth(duration:0.22),value:active)
    }

    private struct LensPressStyle: ButtonStyle {
        @Environment(\.accessibilityReduceMotion) private var reduced
        func makeBody(configuration:Configuration) -> some View {
            configuration.label
                .brightness(configuration.isPressed ? 0.1 : 0)
                .scaleEffect(configuration.isPressed && !reduced ? 0.96 : 1)
                .animation(reduced ? nil : .smooth(duration:0.18),value:configuration.isPressed)
                .hoverEffect(.highlight)
        }
    }

    private var preferences: some View {
        VStack(alignment:.leading,spacing:20) {
            Label("Airo",systemImage:"macbook").font(.title2)
            Picker(NSLocalizedString("mic.label", tableName:"Vision", comment:""),selection:$hold) {
                Text("mode.tap", tableName:"Vision").tag(false)
                Text("누르고 말하기").tag(true)
            }.pickerStyle(.segmented).disabled(r.wanted || r.waitingForMac)
            Toggle("마이크를 끌 때 작업도 중단",isOn:$cancel).disabled(r.wanted || r.waitingForMac)
            SilencePicker(sync: r.timeSetting)
            Text("마이크를 켠 기기로 자동 전환됩니다.").font(.footnote).foregroundStyle(.secondary)
            Button("Mac 등록 삭제",role:.destructive) { deleting=true }.disabled(r.wanted || r.waitingForMac)
        }.padding(28).frame(width:440)
    }

    private var pairing: some View {
        VStack(spacing:20) {
            Image(systemName:"visionpro").font(.system(size:44))
            Text("Airo").font(.largeTitle.bold())
            if !r.verification.isEmpty {
                Text("두 기기의 숫자가 같을 때만 승인하세요.")
                Text(verbatim:r.verification).font(.largeTitle.monospacedDigit()).privacySensitive()
                HStack {
                    Button("거절",role:.cancel) { r.disconnect() }
                    Button("승인") { r.confirm() }.disabled(r.confirmed).tint(.mint)
                }
            } else if r.registered {
                SilencePicker(sync: r.timeSetting)
                if !r.paused { ProgressView() }
                Button("다시 연결") { r.join() }
                Button("Mac 등록 삭제",role:.destructive) { deleting=true }.disabled(r.wanted || r.waitingForMac)
            } else {
                Text("pairing.help", tableName:"Vision")
                    .fixedSize(horizontal:false,vertical:true)
                SecureField("연결 코드",text:$r.code)
                    .textFieldStyle(.roundedBorder).privacySensitive()
                    .autocorrectionDisabled().textInputAutocapitalization(.never)
                    .onSubmit { r.join() }
                Button { r.join() } label: {
                    Label("연결",systemImage:"link").frame(maxWidth:.infinity)
                }.disabled(r.code.isEmpty).tint(.mint)
            }
            Text(localized(r.storeWarning.isEmpty ? r.status : r.storeWarning))
                .font(.callout).foregroundStyle(.secondary)
        }.multilineTextAlignment(.center).padding(32).frame(width:470)
            .glassBackgroundEffect()
    }
}
